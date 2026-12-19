# elica-rangehood-matter

Bridge Elica rangehoods to a Matter controller. The bridge emulates the rangehood's 433 MHz remote: it transmits the remote's button codes through a CC1101 radio wired to a Raspberry Pi's SPI pins. Each rangehood becomes two Matter devices, a fan with four speeds and a light. It runs on its own with Docker Compose, or under [matter-manager](https://github.com/Crystal-Matter/matter-manager). [Crystal Matter](https://github.com/Crystal-Matter/matter)

The remote is one way, so the bridge can't read the rangehood. It shows what it last sent, and keeps that across restarts. If someone uses the rangehood's own buttons or remote, the bridge is out of step with it. Use the same buttons to put the rangehood back to what the home app shows.

## Hardware

- Raspberry Pi 5
- CC1101 transceiver module (433MHz variant recommended)
- Compatible Elica range hood that uses the matching remote protocol (you can capture codes for your device using a flipper zero)
- I use this [PCB adapter](https://securipi.co.uk/cc1101.pdf) - available [on ebay](https://www.ebay.co.uk/itm/135176300449)

## Wiring (example)

Example wiring for CC1101 on Raspberry Pi SPI0 (`/dev/spidev0.0`):

| Signal | CC1101 pin | Raspberry Pi pin |
|---|---|---|
| Ground | 1 `GND` | `GND` (physical pin `20`) |
| Power | 2 `VCC` | `3.3V` (physical pin `17`) |
| Optional GPIO | 3 `GDO0` | `GPIO25` (physical pin `22`) |
| Chip Select | 4 `CSN` | `GPIO8` (CE0, physical pin `24`) |
| SPI Clock | 5 `SCK` | `GPIO11` (SCLK, physical pin `23`) |
| SPI MOSI | 6 `MOSI` | `GPIO10` (MOSI, physical pin `19`) |
| SPI MISO | 7 `MISO` | `GPIO9` (MISO, physical pin `21`) |

Notes:

- CC1101 is `3.3V` only. Do not power it from `5V`.
- Keep wiring short and ground shared.
- A short wire antenna (about `17.3 cm`, quarter-wave at 433MHz) often improves range.
- Part no. E07-M1101D (433M V2.0)
- Runtime defaults in this project are tuned for E07-M1101D (CC1101 + 26MHz crystal) on `433.920MHz` OOK (standard CAME frequency).

## Prerequisites

Enable SPI on the Raspberry Pi:

```sh
sudo raspi-config nonint do_spi 0
sudo reboot
```

After the reboot, check the device is there and note the group that owns it:

```sh
ls -l /dev/spidev0.0
getent group spi
```

## Configuration

Copy `config.example.yaml` to `config.yaml`. A rangehood that uses the same codes as mine needs only an ID and a name:

```yaml
rangehood:
  - id: "kitchen"
    name: "Rangehood"
```

For other models, capture each button with a Flipper Zero and enter the keys it shows:

```yaml
rangehood:
  - id: "kitchen"
    name: "Rangehood"
    repeats: 5
    code_bits: 18
    toggle_light: "00 00 00 00 00 01 FE B5"
    fan_up: "00 00 00 00 00 01 FE 97"
    fan_down: "00 00 00 00 00 01 FE 90"
    fan_off: "00 00 00 00 00 01 FE 95"
radio:
  frequency_hz: 433920000
```

| Rangehood field | Default | Purpose |
| --- | --- | --- |
| `id` | Required | Identifies the rangehood to home apps and is never shown. Lower case letters, digits, `_` or `-`. A new ID is a new rangehood |
| `name` | Required | The fan's name in home apps. The light is named with ` Light` added. At most 26 bytes |
| `repeats` | `5` | How many times each button press is transmitted |
| `code_bits` | `18` | Bits in each CAME code |
| `toggle_light` | `00 00 00 00 00 01 FE B5` | The light button's code, in hex |
| `fan_up` | `00 00 00 00 00 01 FE 97` | The fan up button's code |
| `fan_down` | `00 00 00 00 00 01 FE 90` | The fan down button's code |
| `fan_off` | `00 00 00 00 00 01 FE 95` | The fan off button's code |

| Radio field | Default | Purpose |
| --- | --- | --- |
| `spi_speed_hz` | `50000` | SPI clock speed |
| `frequency_hz` | `433920000` | Carrier frequency |
| `symbol_us` | `333` | Length of one waveform symbol, in microseconds |
| `bit_order` | `msb` | Packet bit order, `msb` or `lsb` |
| `invert` | `false` | Invert the waveform's levels |

All the rangehoods share the one radio. Restart the bridge after editing the config.

### Matter devices

Endpoint 0 is the Matter root and endpoint 1 is the bridge aggregator. The first rangehood's fan is endpoint 2 and its light is endpoint 3. Endpoint numbers are kept in Matter state, so a rangehood keeps its devices when it's renamed or the config is reordered.

- **Fan.** Percentages round up to the next quarter, so 1-25% is speed 1 and 76-100% is speed 4. Low, Medium and High are speeds 1, 2 and 4. Switching the fan on returns it to the speed it last ran at.
- **Light.** The remote has one light button, so the bridge presses it whenever the light should change.

The devices respond while the radio is set up. If the radio can't be found, or a transmission fails, they stop responding and changes are refused. The bridge sets the radio up again every 30 seconds.

## Docker Compose

Run these commands on the Raspberry Pi, on the same LAN as the Matter controller.

Compose mounts `./config.yaml` read-only, stores Matter state in `./matter-data/` and passes the SPI device to the container. Host networking provides Matter UDP and multicast DNS.

Compose runs as UID and GID 1000 by default, with the SPI device's group added. Set these in `.env` if yours differ:

| Setting | Default | Purpose |
| --- | --- | --- |
| `SPI_DEVICE` | `/dev/spidev0.0` | The SPI device the CC1101 is wired to |
| `SPI_GID` | `999` | The ID of the group that owns it, from `getent group spi` |
| `MATTER_UID`, `MATTER_GID` | `1000` | The account the bridge runs as, which needs to read `config.yaml` and write to `matter-data/` |
| `MATTER_PORT` | `5540` | The Matter UDP port |
| `LOG_LEVEL` | `info` | `debug` logs every packet sent to the radio |

```sh
docker compose pull
docker compose up -d
docker compose logs -f elica-rangehood-matter
```

To build locally, uncomment `build: .` in `docker-compose.yml` and run `docker compose up -d --build`.

Use the manual pairing code or QR payload printed on first start to add the bridge to your Matter controller. The bridge uses the Crystal Matter development attestation identity.

### Check the radio

Run the hardware test before pairing, with the bridge stopped. It checks the CC1101's identity and registers, then sends three test patterns and the first rangehood's light code, so the light toggles once.

```sh
docker compose run --rm elica-rangehood-matter --hardware-test
```

It ends with `[PASS]` and exit code 0, or `[FAIL]` and the step that failed with exit code 1. A permission error opening the SPI device means `SPI_GID` doesn't match the device's group.

To transmit a steady carrier for a receiver or spectrum analyser to find:

```sh
docker compose run --rm elica-rangehood-matter --carrier-test 10
```

### With matter-manager

Add the bridge in the manager from `Crystal-Matter/elica-rangehood-matter`. The manager fills in the settings form from `config.schema.json`, and asks for `SPI_DEVICE` and `SPI_GID`. The manager must run on the Raspberry Pi the radio is wired to.

### Upgrading from 0.1

Version 0.1 was a single Matter device with a fixed pairing code, configured through environment variables. This version is a bridge, which home apps see as a different device:

1. Remove the old rangehood from your home app.
2. Move the settings from `.env` into `config.yaml`. `SPI_DEVICE` stays in `.env`.
3. Start the bridge and pair it with the code it prints. The old `data/` directory isn't used.

### Back up or move the bridge

Stop the bridge before backing up `matter-data/`. Copy that directory and `config.yaml` to the new host, then check ownership before starting Compose. Keep the backup private because it contains Matter pairing keys.

### Publish the Docker image

CI publishes the image after every push to `main` that passes the checks. It needs two settings in the GitHub repository, and skips publishing until the variable is set:

- a `DOCKERHUB_USERNAME` variable, the Docker Hub account that owns `stakach/elica-rangehood-matter`
- a `DOCKERHUB_TOKEN` secret, a Docker Hub access token for that account with read and write access

To publish by hand, sign in to Docker Hub, then run `./scripts/publish-image.sh`. It builds statically linked binaries for `linux/amd64` and `linux/arm64` and publishes both as `stakach/elica-rangehood-matter:latest`.

## Run locally

Requires Crystal 1.22 or later and OpenSSL.

```sh
shards install
shards build elica-rangehood-matter
bin/elica-rangehood-matter
```

| Environment variable | Default |
| --- | --- |
| `ELICA_CONFIG_FILE` | `config.yaml` |
| `SPI_DEVICE` | `/dev/spidev0.0` |
| `MATTER_STORAGE_FILE` | `data/elica-rangehood-matter.yml` |
| `MATTER_PORT` | `5540` |
| `LOG_LEVEL` | `info` |

### Replay a capture

`replay_toggle` transmits the frames from a Flipper Zero raw capture, to compare against the bridge's own encoding:

```sh
shards build replay_toggle
bin/replay_toggle --rf-frequency=433920000 --rf-symbol-us=333 --rf-bit-order=msb --replay-count=2
```

It reads `captures/Raw_light_toggle.sub` for the raw frames and `captures/Light_toggle.sub` for the decoded key, and takes `SPI_DEVICE`, `SPI_SPEED_HZ`, `REFERENCE_RAW_CAPTURE` and `REFERENCE_KEY_CAPTURE` from the environment.

## Development

```sh
shards install
shards build ameba
bin/ameba
crystal spec
```

## Contributors

- [Stephen von Takach](https://github.com/stakach) - creator and maintainer
