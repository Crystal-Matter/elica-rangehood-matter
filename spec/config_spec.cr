require "./spec_helper"

private def parse(yaml : String) : Elica::Rangehood::Config
  Elica::Rangehood::Config.parse(yaml)
end

private def hood(extra : String = "") : String
  "rangehood:\n  - id: kitchen\n    name: Rangehood\n#{extra}"
end

describe Elica::Rangehood::Config do
  it "parses the example configuration" do
    config = parse(File.read("#{__DIR__}/../config.example.yaml"))
    config.rangehoods.map(&.id).should eq(["kitchen"])
  end

  it "defaults the radio and the codes to the Elica remote's" do
    config = parse(hood)
    config.radio.spi_speed_hz.should eq(50_000)
    config.radio.frequency_hz.should eq(433_920_000)
    config.radio.symbol_us.should eq(333)
    config.radio.polarity.should eq(WavePlayer::Polarity::Normal)
    config.radio.wave_bit_order.should eq(WavePlayer::BitOrder::MsbFirst)

    entry = config.rangehoods.first
    entry.repeats.should eq(5)
    entry.code_bits.should eq(18)
    entry.toggle_light.should eq("00 00 00 00 00 01 FE B5")
    entry.fan_label.should eq("Rangehood")
    entry.light_label.should eq("Rangehood Light")
    entry.fan_unique_id.should_not eq(entry.light_unique_id)
  end

  it "reads radio settings and codes" do
    config = parse(<<-YAML)
      radio:
        spi_speed_hz: 100000
        frequency_hz: 868350000
        symbol_us: 320
        bit_order: lsb
        invert: true
      rangehood:
        - id: island
          name: Island
          repeats: 3
          code_bits: 12
          toggle_light: "A B5"
          fan_up: "a97"
          fan_down: "A90"
          fan_off: "A95"
      YAML
    config.radio.frequency_hz.should eq(868_350_000)
    config.radio.polarity.should eq(WavePlayer::Polarity::Inverted)
    config.radio.wave_bit_order.should eq(WavePlayer::BitOrder::LsbFirst)
    config.rangehoods.first.repeats.should eq(3)
  end

  it "rejects configuration it can't use, naming the setting" do
    {
      "rangehood: []"                                      => /at least one rangehood/,
      "rangehood:\n  - id: Kitchen\n    name: Hood"        => /rangehood\[0\]\.id must be/,
      "rangehood:\n  - id: kitchen\n    name: \"\""        => /rangehood\[0\]\.name must be/,
      "rangehood:\n  - id: kitchen\n    name: #{"n" * 27}" => /rangehood\[0\]\.name must be nonempty and at most 26 bytes/,
      hood("    repeats: 0")                               => /rangehood\[0\]\.repeats/,
      hood("    code_bits: 65")                            => /rangehood\[0\]\.code_bits/,
      hood("    fan_up: \"12 3G\"")                        => /rangehood\[0\]\.fan_up must be 1 to 16 hex digits/,
      hood("    fan_off: \"1 0000 0000 0000 0000\"")       => /rangehood\[0\]\.fan_off must be 1 to 16 hex digits/,
      hood("    fan_up: \"1 FE B5\"")                      => /different code for each button/,
      hood("    colour: red")                              => /Invalid configuration/,
      hood("  - id: kitchen\n    name: Other")             => /rangehood\[1\]\.id "kitchen" is already configured/,
      "radio:\n  frequency_hz: 500000000\n#{hood}"         => /radio\.frequency_hz/,
      "radio:\n  symbol_us: 0\n#{hood}"                    => /radio\.symbol_us/,
      "radio:\n  spi_speed_hz: 10\n#{hood}"                => /radio\.spi_speed_hz/,
      "radio:\n  bit_order: sideways\n#{hood}"             => /Invalid configuration/,
      "radio:\n  spi_device: /dev/spidev0.1\n#{hood}"      => /Invalid configuration/,
    }.each do |yaml, message|
      expect_raises(ArgumentError, message) do
        parse(yaml)
        fail "accepted #{yaml.inspect}"
      end
    end
  end
end
