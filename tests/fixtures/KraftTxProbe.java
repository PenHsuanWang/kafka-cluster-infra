import java.time.Duration;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Properties;
import org.apache.kafka.clients.consumer.ConsumerConfig;
import org.apache.kafka.clients.consumer.ConsumerRecord;
import org.apache.kafka.clients.consumer.ConsumerRecords;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.apache.kafka.clients.producer.ProducerConfig;
import org.apache.kafka.clients.producer.ProducerRecord;
import org.apache.kafka.common.serialization.StringDeserializer;
import org.apache.kafka.common.serialization.StringSerializer;

/**
 * KIQ-PR02 Transactional Smoke Qualification Fixture (WP02.7 / KI11-KI12).
 *
 * Uses native KafkaProducer / KafkaConsumer transaction APIs against the pinned
 * cp-kafka client libraries to verify:
 *   1. Committed transactional record IS visible under isolation.level=read_committed.
 *   2. Aborted transactional record is NOT visible under isolation.level=read_committed.
 *
 * Usage (inside confluentinc/cp-kafka:8.2.5 container):
 *   java -cp "/usr/share/java/kafka/*" /fixtures/KraftTxProbe.java \
 *       <bootstrap_servers> <topic> <tx_id> <committed_val> <aborted_val>
 */
public class KraftTxProbe {
    public static void main(String[] args) throws Exception {
        if (args.length != 5) {
            System.err.println(
                "Usage: KraftTxProbe <bootstrap> <topic> <tx_id> <committed_val> <aborted_val>");
            System.exit(2);
        }
        String bootstrap = args[0];
        String topic = args[1];
        String txId = args[2];
        String committedVal = args[3];
        String abortedVal = args[4];

        Properties prodProps = new Properties();
        prodProps.put(ProducerConfig.BOOTSTRAP_SERVERS_CONFIG, bootstrap);
        prodProps.put(ProducerConfig.KEY_SERIALIZER_CLASS_CONFIG, StringSerializer.class.getName());
        prodProps.put(ProducerConfig.VALUE_SERIALIZER_CLASS_CONFIG, StringSerializer.class.getName());
        prodProps.put(ProducerConfig.ACKS_CONFIG, "all");
        prodProps.put(ProducerConfig.ENABLE_IDEMPOTENCE_CONFIG, "true");
        prodProps.put(ProducerConfig.TRANSACTIONAL_ID_CONFIG, txId);
        prodProps.put(ProducerConfig.DELIVERY_TIMEOUT_MS_CONFIG, "30000");
        prodProps.put(ProducerConfig.REQUEST_TIMEOUT_MS_CONFIG, "15000");

        try (KafkaProducer<String, String> producer = new KafkaProducer<>(prodProps)) {
            producer.initTransactions();

            // Transaction 1: Commit
            producer.beginTransaction();
            producer.send(new ProducerRecord<>(topic, "k-commit", committedVal)).get();
            producer.commitTransaction();

            // Transaction 2: Abort
            producer.beginTransaction();
            producer.send(new ProducerRecord<>(topic, "k-abort", abortedVal)).get();
            producer.abortTransaction();
        }

        Properties consProps = new Properties();
        consProps.put(ConsumerConfig.BOOTSTRAP_SERVERS_CONFIG, bootstrap);
        consProps.put(ConsumerConfig.GROUP_ID_CONFIG, "kiq-tx-probe-" + txId);
        consProps.put(ConsumerConfig.KEY_DESERIALIZER_CLASS_CONFIG, StringDeserializer.class.getName());
        consProps.put(ConsumerConfig.VALUE_DESERIALIZER_CLASS_CONFIG, StringDeserializer.class.getName());
        consProps.put(ConsumerConfig.ISOLATION_LEVEL_CONFIG, "read_committed");
        consProps.put(ConsumerConfig.AUTO_OFFSET_RESET_CONFIG, "earliest");
        consProps.put(ConsumerConfig.ENABLE_AUTO_COMMIT_CONFIG, "false");

        List<String> observed = new ArrayList<>();
        try (KafkaConsumer<String, String> consumer = new KafkaConsumer<>(consProps)) {
            consumer.subscribe(Collections.singletonList(topic));
            long deadline = System.currentTimeMillis() + 20_000L;
            boolean sawCommitted = false;
            while (System.currentTimeMillis() < deadline) {
                ConsumerRecords<String, String> recs = consumer.poll(Duration.ofMillis(500));
                for (ConsumerRecord<String, String> rec : recs) {
                    observed.add(rec.value());
                    if (committedVal.equals(rec.value())) {
                        sawCommitted = true;
                    }
                }
                if (sawCommitted) {
                    // Drain briefly to confirm aborted record does not appear
                    ConsumerRecords<String, String> extra = consumer.poll(Duration.ofMillis(1500));
                    for (ConsumerRecord<String, String> rec : extra) {
                        observed.add(rec.value());
                    }
                    break;
                }
            }
        }

        boolean committedVisible = observed.contains(committedVal);
        boolean abortedVisible = observed.contains(abortedVal);
        System.out.printf(
            "{\"committed_visible\": %s, \"aborted_visible\": %s, \"observed_count\": %d}%n",
            committedVisible, abortedVisible, observed.size());

        if (!committedVisible || abortedVisible) {
            System.exit(1);
        }
        System.exit(0);
    }
}
