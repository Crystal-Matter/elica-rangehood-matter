module Elica::Rangehood
  # How the CC1101 is driven. The defaults suit the rangehood's 433.92 MHz remote.
  class RadioConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    enum BitOrder
      Msb
      Lsb
    end

    getter spi_speed_hz : UInt32 = 50_000_u32
    getter frequency_hz : UInt32 = CC1101::DEFAULT_FREQUENCY_HZ
    getter symbol_us : UInt32 = WavePlayer::DEFAULT_SYMBOL_US
    getter bit_order : BitOrder = BitOrder::Msb
    getter? invert : Bool = false

    def initialize
    end

    def polarity : WavePlayer::Polarity
      invert? ? WavePlayer::Polarity::Inverted : WavePlayer::Polarity::Normal
    end

    def wave_bit_order : WavePlayer::BitOrder
      bit_order.lsb? ? WavePlayer::BitOrder::LsbFirst : WavePlayer::BitOrder::MsbFirst
    end

    def validate : Nil
      raise ArgumentError.new("radio.spi_speed_hz must be between 1000 and 10000000") unless (1_000..10_000_000).includes?(@spi_speed_hz)
      # the bands a CC1101 tunes to
      unless {300_000_000..348_000_000, 387_000_000..464_000_000, 779_000_000..928_000_000}.any?(&.includes?(@frequency_hz))
        raise ArgumentError.new("radio.frequency_hz must be within 300-348, 387-464 or 779-928 MHz")
      end
      raise ArgumentError.new("radio.symbol_us must be between 10 and 10000") unless (10..10_000).includes?(@symbol_us)
    end
  end

  class HoodConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    # The light is its own Matter device, named after the rangehood, and a
    # Matter NodeLabel holds 32 bytes
    LIGHT_SUFFIX   = " Light"
    MAX_NAME_BYTES = 32 - LIGHT_SUFFIX.bytesize

    # Lower case letters, digits, '_' and '-'
    ID_FORMAT = /\A[a-z0-9_-]{1,32}\z/

    # Hex digits, with spaces allowed between them, as a Flipper Zero shows a key
    CODE_FORMAT = /\A[0-9a-fA-F ]+\z/

    CODES = {"toggle_light", "fan_up", "fan_down", "fan_off"}

    # What identifies the rangehood to Matter. It is never shown, so the name
    # can change and the entry can move without home apps seeing new devices.
    getter id : String
    getter name : String
    getter repeats : Int32 = Control::DEFAULT_REPEATS
    getter code_bits : Int32 = Control::DEFAULT_CODE_BITS
    getter toggle_light : String = Control::DEFAULT_TOGGLE_LIGHT
    getter fan_up : String = Control::DEFAULT_FAN_UP
    getter fan_down : String = Control::DEFAULT_FAN_DOWN
    getter fan_off : String = Control::DEFAULT_FAN_OFF

    def fan_label : String
      @name
    end

    def light_label : String
      "#{@name}#{LIGHT_SUFFIX}"
    end

    def fan_unique_id : String
      Digest::SHA256.hexdigest(@id)[0, 32]
    end

    def light_unique_id : String
      Digest::SHA256.hexdigest("#{@id}:light")[0, 32]
    end

    def control(player : WavePlayer) : Control
      Control.new(player, repeats: @repeats, code_bits: @code_bits, toggle_light_hex: @toggle_light,
        fan_up_hex: @fan_up, fan_down_hex: @fan_down, fan_off_hex: @fan_off)
    end

    def validate(index : Int32) : Nil
      path = "rangehood[#{index}]"
      unless ID_FORMAT.matches?(@id)
        raise ArgumentError.new("#{path}.id must be 1 to 32 lower case letters, digits, '_' or '-'")
      end
      if @name.strip.empty? || @name.bytesize > MAX_NAME_BYTES
        raise ArgumentError.new("#{path}.name must be nonempty and at most #{MAX_NAME_BYTES} bytes")
      end
      raise ArgumentError.new("#{path}.repeats must be between 1 and 20") unless (1..20).includes?(@repeats)
      raise ArgumentError.new("#{path}.code_bits must be between 1 and 64") unless (1..64).includes?(@code_bits)

      codes = {@toggle_light, @fan_up, @fan_down, @fan_off}.map_with_index do |code, position|
        validate_code("#{path}.#{CODES[position]}", code)
      end
      raise ArgumentError.new("#{path} must use a different code for each button") unless codes.to_a.uniq.size == codes.size
    end

    # The key as the remote sends it, which is its lowest `code_bits` bits
    private def validate_code(path : String, code : String) : UInt64
      digits = code.delete(' ')
      unless CODE_FORMAT.matches?(code) && (1..16).includes?(digits.size)
        raise ArgumentError.new("#{path} must be 1 to 16 hex digits, spaces are allowed between them")
      end
      CAME.parse_key(code, @code_bits)
    end
  end

  class Config
    include YAML::Serializable
    include YAML::Serializable::Strict

    getter radio : RadioConfig = RadioConfig.new

    @[YAML::Field(key: "rangehood")]
    getter rangehoods : Array(HoodConfig)

    def self.parse(yaml : String) : Config
      config = from_yaml(yaml)
      config.validate
      config
    rescue error : YAML::ParseException
      raise ArgumentError.new("Invalid configuration: #{error.message}")
    end

    def validate : Nil
      @radio.validate
      raise ArgumentError.new("rangehood must list at least one rangehood") if @rangehoods.empty?

      ids = Set(String).new
      @rangehoods.each_with_index do |entry, index|
        entry.validate(index)
        raise ArgumentError.new("rangehood[#{index}].id #{entry.id.inspect} is already configured") unless ids.add?(entry.id)
      end
    end
  end
end
