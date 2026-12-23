# loguru-logger-lite

Configure [Loguru](https://github.com/Delgan/loguru) for stdout, stderr, files and Kafka.
Version 0.1.0 requires Python 3.10 or later.

## Installation

Install the published package from PyPI.

```bash
python -m pip install loguru-logger-lite
```

To use the code in this checkout, run `python -m pip install -e .` from the repository root.

## Console logging

`Logger.get_default_logger()` sends the standard levels TRACE through WARNING to stdout
and ERROR and CRITICAL to stderr. Both this method and `Logger.get_logger()` replace
the existing handlers on Loguru's shared logger.

```python
from loguru_logger_lite import Logger

logger = Logger.get_default_logger()
logger.info('Service started')
logger.error('Connection failed')
```

The default format includes the module, component, process ID, level, timestamp and message.

## File and Kafka logging

Pass a list of `Sink` objects to `Logger.get_logger()`. Each sink has its own minimum
level and output format. Use `BaseSinkOptions` for stdout and stderr, `FileSinkOptions`
for a file and `KafkaSinkOptions` for Kafka.

This example writes plain text to a file and sends JSON to an existing Kafka topic
named `test_topic` on a local broker.

```python
from loguru_logger_lite import (
    FileSinkOptions, KafkaSinkOptions, Logger, LogLevels, Sink, Sinks,
)

logger = Logger.get_logger([
    Sink(
        name=Sinks.FILE,
        opts=FileSinkOptions(path='app.log', level=LogLevels.DEBUG.value),
    ),
    Sink(
        name=Sinks.KAFKA,
        opts=KafkaSinkOptions(
            level=LogLevels.INFO.value,
            bootstrap_servers=['127.0.0.1:9092'],
            sink_topic='test_topic',
            serialize=True,
        ),
    ),
])

logger.debug('Written to the file only')
logger.info('Written to the file and sent to Kafka')
```

File and Kafka sinks use formatted text by default. Set `serialize=True` on a sink
to get Loguru JSON. The `text` field contains the formatted line and `record` contains
the message, level, timestamp and other log metadata.

### Kafka options

- `bootstrap_servers` lists the broker addresses that the client can reach.
- `sink_topic` selects the destination topic.
- `producer_config` passes optional [KafkaProducer settings](https://kafka-python.readthedocs.io/en/master/apidoc/KafkaProducer.html)
  to kafka-python. The default `value_serializer` encodes the formatted text or JSON as
  UTF-8 bytes. A custom `value_serializer` takes precedence and receives the Loguru
  message, including its `.record` attribute.

### Add Kafka to an existing Loguru logger

`Logger.get_kafka_sink()` returns a `Sink` with a callable in `.sink` and Loguru
options in `.opts`. Register both with [`logger.add()`](https://loguru.readthedocs.io/en/stable/api/logger.html)
to keep the existing handlers.

```python
from loguru import logger
from loguru_logger_lite import KafkaSinkOptions, Logger, LogLevels

kafka_sink = Logger.get_kafka_sink(KafkaSinkOptions(
    level=LogLevels.INFO.value,
    bootstrap_servers=['127.0.0.1:9092'],
    sink_topic='test_topic',
))

handler_id = logger.add(kafka_sink.sink, **kafka_sink.opts.model_dump(exclude_none=True))
try:
    logger.info('Sent to Kafka and the existing handlers')
finally:
    logger.remove(handler_id)
```

## Tests

Run the unit tests from the repository root without a Kafka broker.

```bash
python -m unittest discover -s tests -k TestLogger -v
```

The full suite also sends and consumes messages on the local `test_topic` topic.
Start a test broker and create the topic before running the suite. The tests connect
to `127.0.0.1:9092` by default. Set `KAFKA_PORT_EXTERNAL` in the shell to override the port.

```bash
python -m unittest discover -s tests -v
```

## License

MIT. Author [Dmitry Amanov](https://github.com/doctor3030).