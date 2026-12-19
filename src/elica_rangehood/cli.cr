require "./diagnostics"

module Elica::Rangehood
  module CLI
    DEFAULT_CONFIG  = "config.yaml"
    DEFAULT_STORAGE = "data/elica-rangehood-matter.yml"

    private NETWORK_RETRY_INTERVAL = 1.second

    HELP = <<-TEXT
      Usage: elica-rangehood-matter [--version | --hardware-test | --carrier-test SECONDS]

      --hardware-test          Check the radio, send test patterns and the first rangehood's light code, then exit
      --carrier-test SECONDS   Transmit a carrier for a receiver or spectrum analyser to find, then exit

      ELICA_CONFIG_FILE     Radio and rangehood configuration (default: #{DEFAULT_CONFIG})
      SPI_DEVICE            SPI device the CC1101 is wired to (default: #{CC1101Radio::DEFAULT_SPI_DEVICE})
      MATTER_STORAGE_FILE   Persistent Matter state (default: #{DEFAULT_STORAGE})
      MATTER_PORT           Matter UDP port (default: #{Matter::Device::DEFAULT_PORT})
      LOG_LEVEL             Minimum log level (default: info)
      TEXT

    def self.run(args : Array(String) = ARGV) : Int32
      if args == ["--help"] || args == ["-h"]
        puts HELP
        return 0
      end
      if args == ["--version"]
        puts VERSION
        return 0
      end
      carrier_seconds = carrier_test_seconds(args)
      unless args.empty? || args == ["--hardware-test"] || carrier_seconds
        raise ArgumentError.new("Use --help for configuration")
      end

      ::Log.setup("*", ::Log::Severity.parse(ENV["LOG_LEVEL"]? || "info"))
      config_path = ENV["ELICA_CONFIG_FILE"]? || DEFAULT_CONFIG
      config = Config.parse(File.read(config_path))
      spi_device = ENV["SPI_DEVICE"]? || CC1101Radio::DEFAULT_SPI_DEVICE

      return Diagnostics.carrier_test(config, spi_device, carrier_seconds) if carrier_seconds
      return Diagnostics.hardware_test(config, spi_device) unless args.empty?

      Log.info { "elica-rangehood-matter #{VERSION}" }
      storage_path = ENV["MATTER_STORAGE_FILE"]? || DEFAULT_STORAGE
      port = matter_port(ENV["MATTER_PORT"]?)

      stopping = Channel(Nil).new
      Process.on_terminate { stopping.close }
      return 0 unless ip_addresses = wait_for_network(stopping)

      Dir.mkdir_p(File.dirname(storage_path), mode: 0o700)
      storage = Matter::Storage::YamlFile.new(storage_path)
      bridge = Bridge.new(config, storage, CC1101Radio.new(config.radio, spi_device), port: port, ip_addresses: ip_addresses)

      bridge.start
      return 1 unless bridge.running?

      spawn do
        stopping.receive?
        bridge.shutdown!
      end
      bridge.await_shutdown
      0
    rescue error : ArgumentError | IO::Error | Matter::Error
      STDERR.puts "elica-rangehood-matter: #{error.message}"
      1
    ensure
      storage.try { |backend| backend.close if backend.open? }
    end

    private def self.carrier_test_seconds(args : Array(String)) : Int32?
      return unless args.size == 2 && args[0] == "--carrier-test"

      seconds = args[1].to_i?
      raise ArgumentError.new("--carrier-test takes a number of seconds between 1 and 600") unless seconds && (1..600).includes?(seconds)
      seconds
    end

    private def self.wait_for_network(stopping : Channel(Nil)) : Array(Socket::IPAddress)?
      addresses = Matter::Network.local_ip_addresses_by_interface.values.flatten
      if addresses.empty?
        Log.warn { "Waiting for a usable LAN address before starting Matter" }
        while addresses.empty?
          select
          when stopping.receive?
            return
          when timeout(NETWORK_RETRY_INTERVAL)
            addresses = Matter::Network.local_ip_addresses_by_interface.values.flatten
          end
        end
      end
      Matter::Network.select_local_ip_addresses(addresses)
    end

    private def self.matter_port(value : String?) : Int32
      return Matter::Device::DEFAULT_PORT unless value

      port = value.to_i?
      raise ArgumentError.new("MATTER_PORT must be an integer between 0 and 65535") unless port && (0..65_535).includes?(port)
      port
    end
  end
end
