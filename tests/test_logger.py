import json
import os
import time
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch
from uuid import uuid4

from kafka import KafkaConsumer, Serializer, TopicPartition
from loguru import logger as loguru_base

from loguru_logger_lite import (
    BaseSinkOptions, FileSinkOptions, KafkaSinkOptions, Logger, LogLevels, Sink, Sinks,
)


class RecordSerializer(Serializer):
    def serialize(self, topic, headers, data):
        record = data.record
        payload = {
            'module': record['module'],
            'component': record['name'],
            'pid': record['process'].id,
            'level': record['level'].name,
            'timestamp': int(record['time'].timestamp() * 1000),
            'message': record['message'],
        }
        return json.dumps(payload, ensure_ascii=False).encode('utf-8')


class TestLogger(TestCase):
    def tearDown(self):
        loguru_base.remove()

    def test_default_logger(self):
        stdout, stderr = StringIO(), StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            logger = Logger.get_default_logger()
            for level in LogLevels:
                logger.log(level.name, f'event-{level.name}')

        for level in LogLevels:
            with self.subTest(level=level.name):
                message = f'event-{level.name}'
                target, other = (stdout, stderr) if level.value < LogLevels.ERROR.value else (stderr, stdout)
                self.assertIn(message, target.getvalue())
                self.assertNotIn(message, other.getvalue())

    def test_textio_logger(self):
        output = StringIO()
        with redirect_stdout(output):
            opts = BaseSinkOptions(level=LogLevels.WARNING.value, format='{message}')
            logger = Logger.get_logger([Sink(name=Sinks.STDOUT, opts=opts)])
            logger.info('filtered')
            logger.warning('visible')
        self.assertEqual(output.getvalue().splitlines(), ['visible'])

    def test_file_logger(self):
        with TemporaryDirectory() as directory:
            for serialize in (False, True):
                with self.subTest(serialize=serialize):
                    path = Path(directory) / f'{serialize}.log'
                    opts = FileSinkOptions(
                        path=str(path), level=LogLevels.INFO.value, format='{message}',
                        serialize=serialize, encoding='utf-8',
                    )
                    logger = Logger.get_logger([Sink(name=Sinks.FILE, opts=opts)])
                    logger.info('Café | file')
                    logger.remove()
                    output = path.read_text(encoding='utf-8')
                    if serialize:
                        payload = json.loads(output)
                        self.assertEqual(payload['record']['message'], 'Café | file')
                        self.assertEqual(payload['text'].strip(), 'Café | file')
                    else:
                        self.assertEqual(output.splitlines(), ['Café | file'])

    @patch('loguru_logger_lite.logger.KafkaProducer')
    def test_kafka_default_serializer(self, producer):
        for serialize in (False, True):
            with self.subTest(serialize=serialize):
                opts = KafkaSinkOptions(
                    level=LogLevels.INFO.value, bootstrap_servers=['127.0.0.1:9092'],
                    sink_topic='test_topic', format='{message}', serialize=serialize,
                )
                logger = Logger.get_logger([Sink(name=Sinks.KAFKA, opts=opts)])
                producer.return_value.send.reset_mock()
                logger.info('Café | Kafka')
                producer.return_value.send.assert_called_once()
                self.assertEqual(producer.return_value.send.call_args.args, (opts.sink_topic,))
                serializer = producer.call_args.kwargs['value_serializer']
                message = producer.return_value.send.call_args.kwargs['value']
                value = serializer.serialize(opts.sink_topic, [], message)
                self.assertIsInstance(value, bytes)
                if serialize:
                    self.assertEqual(json.loads(value)['record']['message'], 'Café | Kafka')
                else:
                    self.assertEqual(value.decode('utf-8').splitlines(), ['Café | Kafka'])

    @patch('loguru_logger_lite.logger.KafkaProducer')
    def test_kafka_custom_serializer(self, producer):
        serializer = RecordSerializer()
        sink = Logger.get_kafka_sink(KafkaSinkOptions(
            level=LogLevels.INFO.value, bootstrap_servers=['127.0.0.1:9092'],
            sink_topic='test_topic', producer_config={'value_serializer': serializer},
        ))
        loguru_base.add(sink.sink, **sink.opts.model_dump(exclude_none=True))
        loguru_base.info('Café | Kafka')
        self.assertIs(producer.call_args.kwargs['value_serializer'], serializer)
        message = producer.return_value.send.call_args.kwargs['value']
        payload = json.loads(serializer.serialize('test_topic', [], message))
        self.assertEqual(payload['timestamp'], int(message.record['time'].timestamp() * 1000))
        self.assertEqual(payload['message'], 'Café | Kafka')
        self.assertEqual(payload['level'], 'INFO')


class TestKafkaIntegration(TestCase):
    topic = 'test_topic'

    def setUp(self):
        port = os.getenv('KAFKA_PORT_EXTERNAL', '9092')
        self.servers = [f'127.0.0.1:{port}']
        self.consumer = KafkaConsumer(
            bootstrap_servers=self.servers, group_id=None, enable_auto_commit=False,
            allow_auto_create_topics=False, bootstrap_timeout_ms=5000,
        )
        self.addCleanup(self.consumer.close)
        # Start at each partition's current end without changing consumer group offsets.
        partitions = [TopicPartition(self.topic, p) for p in self.consumer.partitions_for_topic(self.topic)]
        self.assertTrue(partitions, f'Topic {self.topic} is unavailable on {self.servers}')
        self.consumer.assign(partitions)
        for partition, offset in self.consumer.end_offsets(partitions, timeout_ms=5000).items():
            self.consumer.seek(partition, offset)
        loguru_base.remove()
        self.addCleanup(loguru_base.remove)

    def _assert_delivery(self, logger, *, custom):
        marker = uuid4().hex
        marker_bytes = marker.encode('ascii')
        expected = [(level.name, f'{marker} | Café | {level.name}') for level in LogLevels]
        for level, message in expected:
            logger.log(level, message)

        received = []
        deadline = time.monotonic() + 10
        while len(received) < len(expected) and time.monotonic() < deadline:
            for batch in self.consumer.poll(timeout_ms=250).values():
                for item in batch:
                    if not item.value or marker_bytes not in item.value:
                        continue
                    payload = json.loads(item.value)
                    if custom:
                        self.assertIsInstance(payload['timestamp'], int)
                        received.append((payload['level'], payload['message']))
                    else:
                        record = payload['record']
                        received.append((record['level']['name'], record['message']))
        self.assertCountEqual(received, expected)

    def test_kafka_logger(self):
        opts = KafkaSinkOptions(
            level=LogLevels.TRACE.value, bootstrap_servers=self.servers,
            sink_topic=self.topic, serialize=True,
        )
        logger = Logger.get_logger([Sink(name=Sinks.KAFKA, opts=opts)])
        self._assert_delivery(logger, custom=False)

    def test_kafka_sink_standalone(self):
        sink = Logger.get_kafka_sink(KafkaSinkOptions(
            level=LogLevels.TRACE.value, bootstrap_servers=self.servers,
            sink_topic=self.topic, producer_config={'value_serializer': RecordSerializer()},
        ))
        loguru_base.add(sink.sink, **sink.opts.model_dump(exclude_none=True))
        self._assert_delivery(loguru_base, custom=True)
