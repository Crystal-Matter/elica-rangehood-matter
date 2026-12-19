module Elica::Rangehood
  # Checks run from the command line while wiring up the radio. Each returns
  # the process's exit code.
  module Diagnostics
    def self.hardware_test(config : Config, spi_device : String) : Int32
      radio_config = config.radio
      hood = config.rangehoods.first
      puts "Hardware test"
      describe_radio(radio_config, spi_device)
      puts ""

      started_at = Time.instant
      spi : SpiDevice? = nil
      begin
        spi = SpiDevice.new(spi_device, radio_config.spi_speed_hz)
        puts "[1/8] SPI device opened"

        radio = CC1101.new(spi)
        puts "[2/8] CC1101 driver initialized"

        radio.reset
        puts "[3/8] CC1101 reset command sent"

        partnum = radio.partnum
        raise "unexpected PARTNUM 0x#{hex(partnum)} (expected 0x#{hex(CC1101::EXPECTED_PARTNUM)})" if partnum != CC1101::EXPECTED_PARTNUM
        puts "[4/8] CC1101 detected (PARTNUM=0x#{hex(partnum)}, VERSION=0x#{hex(radio.version)}, state=0x#{hex(radio.state)})"

        radio.configure_ook(radio_config.frequency_hz, radio_config.symbol_us)
        puts "[5/8] CC1101 configured for OOK at #{radio_config.frequency_hz} Hz"

        check_registers(radio, radio_config)
        puts "[6/8] CC1101 register readback passed"

        HoodConfig::CODES.zip({hood.toggle_light, hood.fan_up, hood.fan_down, hood.fan_off}) do |label, key|
          raise "#{label} CAME pulse sequence is empty" if CAME::Frame.new(key, hood.code_bits).pulses.empty?
        end
        puts "[7/8] CAME frame encoding passed for rangehood #{hood.id}"

        check_fifo(radio)
        send_patterns(radio, radio_config, hood)
        puts "[8/8] OOK diagnostic packets sent (A=0xFF, B=0x00, C=0xAA, D=CAME)"

        puts ""
        puts "[PASS] Hardware diagnostics completed in #{(Time.instant - started_at).total_milliseconds.round(1)} ms"
        0
      rescue error
        puts ""
        puts "[FAIL] Hardware diagnostics failed: #{error.message}"
        1
      ensure
        spi.try &.close
      end
    end

    def self.carrier_test(config : Config, spi_device : String, seconds : Int32) : Int32
      radio_config = config.radio
      puts "RF carrier test, #{seconds} seconds"
      describe_radio(radio_config, spi_device)
      puts ""

      started_at = Time.instant
      spi : SpiDevice? = nil
      begin
        spi = SpiDevice.new(spi_device, radio_config.spi_speed_hz)
        radio = CC1101.new(spi)
        radio.reset
        radio.configure_ook(radio_config.frequency_hz, radio_config.symbol_us)

        packet = Bytes.new(WavePlayer::MAX_PACKET_BYTES, 0xFF_u8)
        deadline = started_at + seconds.seconds
        sent = 0
        while Time.instant < deadline
          radio.transmit(packet)
          sent += 1
        end

        puts "[PASS] Sent #{sent} high-carrier packets in #{(Time.instant - started_at).total_seconds.round(2)} s"
        0
      rescue error
        puts "[FAIL] RF carrier test failed: #{error.message}"
        1
      ensure
        spi.try &.close
      end
    end

    private def self.describe_radio(config : RadioConfig, spi_device : String) : Nil
      puts "SPI device: #{spi_device}"
      puts "SPI speed (Hz): #{config.spi_speed_hz}"
      puts "RF frequency (Hz): #{config.frequency_hz}"
      puts "RF symbol (us): #{config.symbol_us}"
      puts "RF bit order: #{config.bit_order.to_s.downcase}"
      puts "Waveform polarity: #{config.polarity.to_s.downcase}"
    end

    private def self.check_registers(radio : CC1101, config : RadioConfig) : Nil
      freq2, freq1, freq0 = frequency_registers(config.frequency_hz)
      mdmcfg4, mdmcfg3 = data_rate_registers(config.symbol_us)
      {
        "FREQ2"    => {CC1101::FREQ2, freq2},
        "FREQ1"    => {CC1101::FREQ1, freq1},
        "FREQ0"    => {CC1101::FREQ0, freq0},
        "MDMCFG4"  => {CC1101::MDMCFG4, mdmcfg4},
        "MDMCFG3"  => {CC1101::MDMCFG3, mdmcfg3},
        "MDMCFG2"  => {CC1101::MDMCFG2, 0x30_u8},
        "MDMCFG1"  => {CC1101::MDMCFG1, 0x00_u8},
        "PKTCTRL1" => {CC1101::PKTCTRL1, 0x00_u8},
        "PKTCTRL0" => {CC1101::PKTCTRL0, 0x00_u8},
        "FSCTRL1"  => {CC1101::FSCTRL1, 0x06_u8},
        "MCSM0"    => {CC1101::MCSM0, 0x18_u8},
        "MCSM1"    => {CC1101::MCSM1, 0x30_u8},
        "FREND0"   => {CC1101::FREND0, 0x11_u8},
        "DEVIATN"  => {CC1101::DEVIATN, 0x00_u8},
        "IOCFG2"   => {CC1101::IOCFG2, 0x06_u8},
        "IOCFG0"   => {CC1101::IOCFG0, 0x06_u8},
      }.each do |name, (address, expected)|
        actual = radio.read_reg(address)
        raise "#{name} readback mismatch: expected 0x#{hex(expected)}, got 0x#{hex(actual)}" unless actual == expected
      end
    end

    # Writes a test pattern and reads TXBYTES back, to confirm burst writes reach the FIFO
    private def self.check_fifo(radio : CC1101) : Nil
      radio.idle
      radio.strobe(CC1101::SFTX)
      radio.write_reg(CC1101::PKTLEN, 8_u8)
      radio.write_burst(0x3F_u8, Bytes.new(8, 0xFF_u8))
      queued = radio.read_reg(CC1101::TXBYTES) & 0x7F
      puts "       TX FIFO after burst write: #{queued} bytes (expected 8)"
      raise "TX FIFO empty after burst write, SPI burst transfers aren't working" if queued == 0
      radio.strobe(CC1101::SFTX)
    end

    # Three distinctive patterns with gaps between them, easy to tell apart on
    # a Flipper Zero, then the rangehood's light code
    private def self.send_patterns(radio : CC1101, config : RadioConfig, hood : HoodConfig) : Nil
      puts "       [A] Sending 0xFF x64 (all on), expect a carrier..."
      radio.transmit(Bytes.new(64, 0xFF_u8))
      sleep 500.milliseconds

      puts "       [B] Sending 0x00 (all off), expect silence..."
      radio.transmit(Bytes.new(1, 0x00_u8))
      sleep 500.milliseconds

      puts "       [C] Sending 0xAA x8 (alternating), expect a square wave..."
      radio.transmit(Bytes.new(8, 0xAA_u8))
      sleep 500.milliseconds

      puts "       [D] Sending rangehood #{hood.id}'s light code, its light toggles..."
      player = WavePlayer.new(radio, config.polarity, config.wave_bit_order, config.symbol_us)
      player.play(CAME::Frame.new(hood.toggle_light, hood.code_bits).pulses, 1)
    end

    private def self.hex(value : UInt8) : String
      value.to_s(16).upcase.rjust(2, '0')
    end

    private def self.frequency_registers(frequency_hz : UInt32) : Tuple(UInt8, UInt8, UInt8)
      crystal_hz = 26_000_000_u64
      word = (((frequency_hz.to_u64 * (1_u64 << 16)) + (crystal_hz // 2)) // crystal_hz).to_u32
      {((word >> 16) & 0xFF).to_u8, ((word >> 8) & 0xFF).to_u8, (word & 0xFF).to_u8}
    end

    private def self.data_rate_registers(symbol_us : UInt32) : Tuple(UInt8, UInt8)
      target_baud = 1_000_000.0 / symbol_us
      best_error = Float64::INFINITY
      best = {0_u8, 0_u8}

      0_u8.upto(15_u8) do |exponent|
        0_u8.upto(255_u8) do |mantissa|
          baud = ((256.0 + mantissa) * (2.0 ** exponent) * 26_000_000.0) / (2.0 ** 28)
          error = (baud - target_baud).abs
          next unless error < best_error

          best_error = error
          best = {exponent, mantissa}
        end
      end
      best
    end
  end
end
