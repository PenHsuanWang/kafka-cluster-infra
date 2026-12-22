import java.io.FileInputStream;
import java.io.InputStream;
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
import org.apache.kafka.clients.producer.RecordMetadata;
import org.apache.kafka.common.TopicPartition;
import org.apache.kafka.common.errors.TransactionalIdAuthorizationException;
import org.apache.kafka.common.serialization.StringDeserializer;
import org.apache.kafka.common.serialization.StringSerializer;

/**
 * KIQ-PR02 / KIQ-PR03 Transactional Isolation Smoke Qualification Fixture (WP02.7 / R06 / PR03-R08).
 *
 * Uses native KafkaProducer / KafkaConsumer transaction APIs against an explicit
 * deterministic partition (partition 0) to prove:
 *   1. Transaction 1 commits committed_val at committed_offset (acks=all, idempotence=true).
 *   2. Transaction 2 writes aborted_val at aborted_offset and aborts cleanly.
 *   3. Transaction 3 commits sentinel_val at sentinel_offset (> aborted_offset) as an
 *      explicit consumption progress barrier.
 *   4. Positive control (isolation.level=read_uncommitted) reads through sentinel_offset
 *      and verifies that aborted_val WAS physically written to partition 0.
 *   5. Isolation check (isolation.level=read_committed) reads through sentinel_offset
 *      and verifies committed_val and sentinel_val ARE visible while aborted_val is ABSENT.
 *
 * Backward-compatible secure extension (PR03 R08):
 *   - 6 args (PR02 plaintext):
 *       <bootstrap> <topic> <tx_id> <committed_val> <aborted_val> <sentinel_val>
 *   - 8 args (PR03 SASL_SSL):
 *       <bootstrap> <topic> <tx_id> <committed_val> <aborted_val> <sentinel_val>
 *       <producer_props_file> <consumer_props_file> [group_prefix]
 *   - 4 args negative auth mode (PR03 ES15 unauthorized transactional ID):
 *       --expect-tx-auth-denied <bootstrap> <unauthorized_tx_id> <producer_props_file>
 */
public class KraftTxProbe {
    private static final int TARGET_PARTITION = 0;
    private static final long POLL_DEADLINE_MS = 25_000L;

    private static void loadPropsFile(Properties props, String path) throws Exception {
        if (path == null || path.isEmpty() || "-".equals(path)) {
            return;
        }
        try (InputStream in = new FileInputStream(path)) {
            props.load(in);
        }
    }

    private static List<String> consumeThroughBarrier(
            String bootstrap,
            String topic,
            String groupId,
            String isolationLevel,
            long barrierOffset,
            String barrierValue,
            String consumerPropsFile) throws Exception {
        Properties props = new Properties();
        loadPropsFile(props, consumerPropsFile);
        props.put(ConsumerConfig.BOOTSTRAP_SERVERS_CONFIG, bootstrap);
        props.put(ConsumerConfig.GROUP_ID_CONFIG, groupId);
        props.put(ConsumerConfig.KEY_DESERIALIZER_CLASS_CONFIG, StringDeserializer.class.getName());
        props.put(ConsumerConfig.VALUE_DESERIALIZER_CLASS_CONFIG, StringDeserializer.class.getName());
        props.put(ConsumerConfig.ISOLATION_LEVEL_CONFIG, isolationLevel);
        props.put(ConsumerConfig.AUTO_OFFSET_RESET_CONFIG, "earliest");
        props.put(ConsumerConfig.ENABLE_AUTO_COMMIT_CONFIG, "false");

        TopicPartition tp = new TopicPartition(topic, TARGET_PARTITION);
        List<String> values = new ArrayList<>();
        boolean reachedBarrier = false;

        try (KafkaConsumer<String, String> consumer = new KafkaConsumer<>(props)) {
            consumer.assign(Collections.singletonList(tp));
            consumer.seekToBeginning(Collections.singletonList(tp));

            long deadline = System.currentTimeMillis() + POLL_DEADLINE_MS;
            while (System.currentTimeMillis() < deadline) {
                ConsumerRecords<String, String> records = consumer.poll(Duration.ofMillis(500));
                for (ConsumerRecord<String, String> rec : records) {
                    values.add(rec.value());
                    if (rec.offset() >= barrierOffset && barrierValue.equals(rec.value())) {
                        reachedBarrier = true;
                    }
                }
                if (reachedBarrier) {
                    break;
                }
            }
        }

        if (!reachedBarrier) {
            throw new IllegalStateException(
                "Timed out waiting for post-abort sentinel barrier ("
                    + barrierValue
                    + " at offset "
                    + barrierOffset
                    + ") under isolation.level="
                    + isolationLevel);
        }
        return values;
    }

    private static void runExpectTxAuthDenied(
            String bootstrap,
            String unauthorizedTxId,
            String producerPropsFile) throws Exception {
        Properties prodProps = new Properties();
        loadPropsFile(prodProps, producerPropsFile);
        prodProps.put(ProducerConfig.BOOTSTRAP_SERVERS_CONFIG, bootstrap);
        prodProps.put(ProducerConfig.KEY_SERIALIZER_CLASS_CONFIG, StringSerializer.class.getName());
        prodProps.put(ProducerConfig.VALUE_SERIALIZER_CLASS_CONFIG, StringSerializer.class.getName());
        prodProps.put(ProducerConfig.ACKS_CONFIG, "all");
        prodProps.put(ProducerConfig.ENABLE_IDEMPOTENCE_CONFIG, "true");
        prodProps.put(ProducerConfig.TRANSACTIONAL_ID_CONFIG, unauthorizedTxId);
        prodProps.put(ProducerConfig.MAX_BLOCK_MS_CONFIG, "15000");
        prodProps.put(ProducerConfig.REQUEST_TIMEOUT_MS_CONFIG, "10000");

        try (KafkaProducer<String, String> producer = new KafkaProducer<>(prodProps)) {
            producer.initTransactions();
            System.err.println("ERROR: initTransactions unexpectedly succeeded for unauthorized tx_id=" + unauthorizedTxId);
            System.exit(1);
        } catch (TransactionalIdAuthorizationException exc) {
            System.out.println("{\"tx_auth_denied\": true, \"exception\": \"TransactionalIdAuthorizationException\"}");
            System.exit(0);
        } catch (Throwable t) {
            Throwable cur = t;
            while (cur != null) {
                if (cur instanceof TransactionalIdAuthorizationException) {
                    System.out.println("{\"tx_auth_denied\": true, \"exception\": \"TransactionalIdAuthorizationException\"}");
                    System.exit(0);
                }
                cur = cur.getCause();
            }
            System.err.println("ERROR: Expected TransactionalIdAuthorizationException, got " + t.getClass().getName() + ": " + t.getMessage());
            System.exit(1);
        }
    }

    public static void main(String[] args) throws Exception {
        if (args.length == 4 && "--expect-tx-auth-denied".equals(args[0])) {
            runExpectTxAuthDenied(args[1], args[2], args[3]);
            return;
        }
        if (args.length != 6 && args.length != 8 && args.length != 9) {
            System.err.println(
                "Usage: KraftTxProbe <bootstrap> <topic> <tx_id> "
                    + "<committed_val> <aborted_val> <sentinel_val> "
                    + "[<producer_props> <consumer_props> [group_prefix]]");
            System.exit(2);
        }
        String bootstrap = args[0];
        String topic = args[1];
        String txId = args[2];
        String committedVal = args[3];
        String abortedVal = args[4];
        String sentinelVal = args[5];
        String prodPropsFile = args.length >= 8 ? args[6] : "";
        String consPropsFile = args.length >= 8 ? args[7] : "";
        String groupPrefix = args.length == 9 ? args[8] : "kiq-tx-";

        Properties prodProps = new Properties();
        loadPropsFile(prodProps, prodPropsFile);
        prodProps.put(ProducerConfig.BOOTSTRAP_SERVERS_CONFIG, bootstrap);
        prodProps.put(ProducerConfig.KEY_SERIALIZER_CLASS_CONFIG, StringSerializer.class.getName());
        prodProps.put(ProducerConfig.VALUE_SERIALIZER_CLASS_CONFIG, StringSerializer.class.getName());
        prodProps.put(ProducerConfig.ACKS_CONFIG, "all");
        prodProps.put(ProducerConfig.ENABLE_IDEMPOTENCE_CONFIG, "true");
        prodProps.put(ProducerConfig.TRANSACTIONAL_ID_CONFIG, txId);
        prodProps.put(ProducerConfig.DELIVERY_TIMEOUT_MS_CONFIG, "30000");
        prodProps.put(ProducerConfig.REQUEST_TIMEOUT_MS_CONFIG, "15000");

        long committedOffset;
        long abortedOffset;
        long sentinelOffset;

        try (KafkaProducer<String, String> producer = new KafkaProducer<>(prodProps)) {
            producer.initTransactions();

            // Transaction 1: Commit on explicit partition 0
            producer.beginTransaction();
            RecordMetadata cm = producer.send(
                new ProducerRecord<>(topic, TARGET_PARTITION, "k-commit", committedVal)).get();
            committedOffset = cm.offset();
            producer.commitTransaction();

            // Transaction 2: Abort on explicit partition 0
            producer.beginTransaction();
            RecordMetadata am = producer.send(
                new ProducerRecord<>(topic, TARGET_PARTITION, "k-abort", abortedVal)).get();
            abortedOffset = am.offset();
            producer.abortTransaction();

            // Transaction 3: Post-abort committed sentinel barrier on explicit partition 0
            producer.beginTransaction();
            RecordMetadata sm = producer.send(
                new ProducerRecord<>(topic, TARGET_PARTITION, "k-sentinel", sentinelVal)).get();
            sentinelOffset = sm.offset();
            producer.commitTransaction();
        }

        if (!(committedOffset < abortedOffset && abortedOffset < sentinelOffset)) {
            System.err.printf(
                "Unexpected offset ordering on partition %d: committed=%d aborted=%d sentinel=%d%n",
                TARGET_PARTITION, committedOffset, abortedOffset, sentinelOffset);
            System.exit(1);
        }

        // Positive control: read_uncommitted MUST observe the aborted record physically on partition 0
        List<String> uncommittedValues = consumeThroughBarrier(
            bootstrap, topic, groupPrefix + "uncommitted-" + txId, "read_uncommitted",
            sentinelOffset, sentinelVal, consPropsFile);
        boolean uncommittedSawAborted = uncommittedValues.contains(abortedVal);

        // Isolation qualification: read_committed MUST observe committed + sentinel and NOT aborted
        List<String> committedValues = consumeThroughBarrier(
            bootstrap, topic, groupPrefix + "committed-" + txId, "read_committed",
            sentinelOffset, sentinelVal, consPropsFile);
        boolean committedVisible = committedValues.contains(committedVal);
        boolean sentinelVisible = committedValues.contains(sentinelVal);
        boolean abortedVisibleReadCommitted = committedValues.contains(abortedVal);

        System.out.printf(
            "{\"partition\": %d, \"committed_offset\": %d, \"aborted_offset\": %d, "
                + "\"sentinel_offset\": %d, \"uncommitted_saw_aborted\": %s, "
                + "\"committed_visible\": %s, \"sentinel_visible\": %s, "
                + "\"aborted_visible_read_committed\": %s}%n",
            TARGET_PARTITION,
            committedOffset,
            abortedOffset,
            sentinelOffset,
            uncommittedSawAborted,
            committedVisible,
            sentinelVisible,
            abortedVisibleReadCommitted);

        if (!uncommittedSawAborted || !committedVisible || !sentinelVisible || abortedVisibleReadCommitted) {
            System.exit(1);
        }
        System.exit(0);
    }
}
