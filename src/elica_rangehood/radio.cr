module Elica::Rangehood
  # The transmitter every rangehood shares. `connect` raises when the radio
  # can't be reached or set up, and is called again after a failed transmit.
  abstract class Radio
    include RadioTransmitter

    abstract def connect : Nil
    abstract def close : Nil
    abstract def description : String
  end

  # A CC1101 on a Linux SPI device
  class CC1101Radio < Radio
    DEFAULT_SPI_DEVICE = "/dev/spidev0.0"

    @spi : SpiDevice?
    @chip : CC1101?

    def initialize(@config : RadioConfig, @spi_device : String = DEFAULT_SPI_DEVICE)
    end

    def description : String
      "CC1101 on #{@spi_device}"
    end

    def connect : Nil
      close
      spi = SpiDevice.new(@spi_device, @config.spi_speed_hz)
      @spi = spi
      chip = CC1101.new(spi)
      chip.reset
      chip.configure_ook(@config.frequency_hz, @config.symbol_us)
      @chip = chip
    rescue error
      close
      raise error
    end

    def transmit(data : Slice(UInt8))
      chip = @chip || raise IO::Error.new("#{description} isn't set up")
      chip.transmit(data)
    end

    def close : Nil
      @chip = nil
      @spi.try(&.close)
      @spi = nil
    end
  end
end
