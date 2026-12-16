#!/usr/bin/env python3
"""Send comma-separated NVIDIA GPU temperatures to an Arduino over a serial port."""

import argparse
import logging
import logging.handlers
import os
import subprocess
import sys
import time

import serial
from serial.tools import list_ports

NVIDIA_SMI_COMMAND = [
    "nvidia-smi",
    "--query-gpu=temperature.gpu",
    "--format=csv,noheader,nounits",
]

CH340_VID = 0x1A86
CH340_PID = 0x7523

DEFAULT_LOG_FILE = "/var/log/gpu-fan.log"
DEFAULT_LOG_LEVEL = "INFO"


def setup_logging() -> logging.Logger:
    """Configure rotated file logging and fall back to stderr if needed."""
    level_name = os.environ.get("GPU_FAN_LOG_LEVEL", DEFAULT_LOG_LEVEL).upper()
    level = getattr(logging, level_name, None)
    if not isinstance(level, int):
        level = logging.INFO

    logger = logging.getLogger("gpu_fan")
    logger.setLevel(level)
    logger.propagate = False

    formatter = logging.Formatter("%(asctime)s %(levelname)s %(message)s")
    log_file = os.environ.get("GPU_FAN_LOG_FILE", DEFAULT_LOG_FILE)

    try:
        handler = logging.handlers.RotatingFileHandler(
            log_file,
            maxBytes=1_048_576,
            backupCount=3,
            encoding="utf-8",
        )
        handler.setFormatter(formatter)
        logger.addHandler(handler)
        logger.info(
            "Logging to %s (level %s)", log_file, logging.getLevelName(level)
        )
    except OSError as exc:
        handler = logging.StreamHandler()
        handler.setFormatter(formatter)
        logger.addHandler(handler)
        logger.warning(
            "Cannot open log file %s: %s; logging to stderr", log_file, exc
        )

    return logger


def read_gpu_temperatures() -> str:
    """Return GPU temperatures as a comma-separated line without a newline."""
    try:
        result = subprocess.run(
            NVIDIA_SMI_COMMAND,
            capture_output=True,
            text=True,
            check=True,
            timeout=5,
        )
    except subprocess.CalledProcessError as exc:
        detail = exc.stderr.strip() if exc.stderr else f"exit code {exc.returncode}"
        raise RuntimeError(f"nvidia-smi failed: {detail}") from exc

    values = [line.strip() for line in result.stdout.splitlines() if line.strip()]
    if not values:
        raise RuntimeError("nvidia-smi returned no temperatures")

    for value in values:
        try:
            int(value)
        except ValueError as exc:
            raise RuntimeError(f"invalid temperature value: {value!r}") from exc

    return ",".join(values)


def find_arduino_port() -> str:
    """Find the serial device of an Arduino with a CH340 USB-serial converter."""
    matches = []
    for info in list_ports.comports():
        description = (info.description or "").lower()
        hwid = (info.hwid or "").lower()

        if info.vid == CH340_VID and info.pid == CH340_PID:
            matches.append(info.device)
        elif info.vid is None and info.pid is None and (
            "ch340" in description
            or f"{CH340_VID:04x}:{CH340_PID:04x}" in hwid
        ):
            matches.append(info.device)

    if not matches:
        raise RuntimeError(
            "Arduino CH340 serial port not found "
            f"(expected VID:PID {CH340_VID:04x}:{CH340_PID:04x})"
        )

    unique_matches = sorted(set(matches))
    if len(unique_matches) > 1:
        raise RuntimeError(
            "Multiple CH340 serial ports found: "
            + ", ".join(unique_matches)
            + ". Use --port to select one."
        )
    return unique_matches[0]


def drain_serial_output(
    port: serial.Serial, rx_buffer: bytearray, logger: logging.Logger
) -> None:
    """Read Arduino status lines from the serial port and write them to the log."""
    waiting = port.in_waiting
    if waiting:
        rx_buffer.extend(port.read(waiting))

    while True:
        newline = rx_buffer.find(b"\n")
        if newline < 0:
            break
        raw_line = bytes(rx_buffer[:newline])
        del rx_buffer[: newline + 1]
        line = raw_line.decode("ascii", errors="replace").strip()
        if line:
            logger.info("Arduino: %s", line)

    if len(rx_buffer) > 4096:
        rx_buffer.clear()


def main() -> None:
    parser = argparse.ArgumentParser(
        description=(
            "Query NVIDIA GPU temperatures with nvidia-smi and send them as a "
            "comma-separated line to an auto-detected CH340 Arduino serial port."
        )
    )
    parser.add_argument(
        "--port",
        default=None,
        help="serial port; auto-detect CH340 (1a86:7523) if omitted",
    )
    parser.add_argument(
        "--baud",
        type=int,
        default=9600,
        help="baud rate (default: %(default)s)",
    )
    parser.add_argument(
        "--interval",
        type=float,
        default=1.0,
        help="send interval in seconds (default: %(default)s)",
    )
    args = parser.parse_args()

    if args.interval <= 0:
        parser.error("--interval must be greater than 0")

    logger = setup_logging()
    logger.info(
        "Starting GPU temperature sender (port=%s, baud=%d, interval=%.2fs)",
        args.port if args.port is not None else "auto",
        args.baud,
        args.interval,
    )

    port = None
    port_name = args.port
    rx_buffer = bytearray()
    next_send = time.monotonic()

    try:
        while True:
            now = time.monotonic()
            if now < next_send:
                time.sleep(next_send - now)

            if port is None:
                try:
                    if port_name is None:
                        port_name = find_arduino_port()
                        logger.info("Detected Arduino on %s", port_name)
                    port = serial.Serial(port_name, args.baud, timeout=0)
                    rx_buffer.clear()
                    logger.info(
                        "Opened serial port %s at %d baud", port_name, args.baud
                    )
                except (RuntimeError, OSError, serial.SerialException) as exc:
                    logger.warning("Serial port unavailable: %s", exc)
                    if args.port is None:
                        port_name = None
                    next_send = time.monotonic() + args.interval
                    continue

            try:
                drain_serial_output(port, rx_buffer, logger)
            except (OSError, serial.SerialException) as exc:
                logger.error("Serial read failed on %s: %s", port_name, exc)
                try:
                    port.close()
                except OSError:
                    pass
                port = None
                rx_buffer.clear()
                if args.port is None:
                    port_name = None
                next_send = time.monotonic() + args.interval
                continue

            try:
                payload = read_gpu_temperatures()
            except (subprocess.SubprocessError, OSError, RuntimeError) as exc:
                logger.error("Failed to read GPU temperatures: %s", exc)
            else:
                try:
                    port.write((payload + "\n").encode("ascii"))
                    port.flush()
                    logger.debug("Sent GPU temperatures: %s", payload)
                except (OSError, serial.SerialException) as exc:
                    logger.error(
                        "Serial write failed on %s: %s", port_name, exc
                    )
                    try:
                        port.close()
                    except OSError:
                        pass
                    port = None
                    rx_buffer.clear()
                    if args.port is None:
                        port_name = None

            next_send += args.interval
            if next_send < time.monotonic():
                # Skip missed ticks instead of sending a burst.
                next_send = time.monotonic() + args.interval
    except KeyboardInterrupt:
        logger.info("Stopped by signal.")
    finally:
        if port is not None:
            try:
                port.close()
            except OSError:
                pass


if __name__ == "__main__":
    main()
