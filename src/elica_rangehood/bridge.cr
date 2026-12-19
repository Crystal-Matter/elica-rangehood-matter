module Elica::Rangehood
  # Rangehoods driven by one 433 MHz transmitter. Each is bridged as two Matter
  # devices, a fan and a light.
  class Bridge < Matter::Device
    AGGREGATOR_ENDPOINT = 1_u16
    FIRST_HOOD_ENDPOINT = AGGREGATOR_ENDPOINT + 1
    STORAGE_COLLECTION  = "elica_rangehood"
    VENDOR_NAME         = "Elica"

    # Bump when a release changes a template's device types, clusters, features
    # or fixed attributes, so controllers read the bridge again
    STRUCTURE_REVISION = 1

    # How long to wait before setting the radio up again after it fails
    RADIO_RETRY = 30.seconds

    # Matter::Device has a Log of its own, which this class would otherwise use
    private Log = Elica::Rangehood::Log

    private alias Info = Matter::Cluster::BridgedDeviceBasicInformation
    private alias OnOff = Matter::Cluster::OnOff
    private record Identity, discriminator : UInt16, pin : UInt32, unique_id : String

    endpoint AGGREGATOR_ENDPOINT, device_type: Matter::DeviceType::AGGREGATOR

    endpoint_template :fan,
      device_type: [Matter::DeviceType::FAN, Matter::DeviceType::BRIDGED_NODE],
      parameters: {name: String, unique_id: String} do
      cluster FanSpeed
      cluster OnOff
      cluster Matter::Cluster::Identify
      # The Fan device type requires Groups
      cluster Matter::Cluster::Groups
      cluster Info, vendor_name: VENDOR_NAME, product_name: "Elica Rangehood Fan", node_label: name,
        unique_id: unique_id, reachable: false
    end

    endpoint_template :light,
      device_type: [Matter::DeviceType::ON_OFF_LIGHT, Matter::DeviceType::BRIDGED_NODE],
      parameters: {name: String, unique_id: String} do
      cluster OnOff, feature_map: :lighting
      cluster Matter::Cluster::Identify
      cluster Matter::Cluster::Groups
      cluster Info, vendor_name: VENDOR_NAME, product_name: "Elica Rangehood Light", node_label: name,
        unique_id: unique_id, reachable: false
    end

    getter hoods = [] of Hood

    @identity : Identity
    @bridge_storage : Matter::Storage::Backend
    @radio : Radio
    @radio_ready = false
    @radio_failure : String?
    @wake = Channel(Nil).new(1)
    @stopping = Channel(Nil).new
    @worker_done : Channel(Nil)?
    @shutdown_started = Atomic(Bool).new(false)

    def initialize(config : Config, storage : Matter::Storage::Backend, @radio : Radio,
                   *, port : Int32 = DEFAULT_PORT, ip_addresses : Array(Socket::IPAddress)? = nil,
                   @radio_retry : Time::Span = RADIO_RETRY)
      storage.open
      @bridge_storage = storage
      @identity = load_identity(storage)
      super(storage, ip_addresses: ip_addresses, port: port)
      configure_hoods(config)
    end

    def device_name : String
      "Elica Rangehood Bridge"
    end

    def primary_device_type_id : UInt32
      Matter::DeviceType::ROOT_NODE
    end

    def vendor_id : UInt16
      Matter::SetupPayload::TEST_VENDOR_ID_MINIMUM
    end

    def product_id : UInt16
      0xE005_u16
    end

    def software_version : UInt32
      SOFTWARE_VERSION
    end

    def software_version_string : String
      VERSION
    end

    def discriminator : UInt16
      @identity.discriminator
    end

    def setup_pin : UInt32
      @identity.pin
    end

    def unique_id : String
      @identity.unique_id
    end

    def running? : Bool
      @started
    end

    def shutdown! : Nil
      return if @shutdown_started.swap(true)

      begin
        @stopping.close
        @worker_done.try(&.receive?)
        @radio.close
      ensure
        super
      end
    end

    # Tells the worker a rangehood wants something sent. Never blocks, the
    # worker reads everything that's wanted once it's awake.
    def wake : Nil
      select
      when @wake.send(nil)
      else
      end
    end

    # One pass of the worker: sets the radio up if it's down, then sends what
    # the rangehoods want. Returns whether the radio is up.
    def process : Bool
      return false unless @radio_ready || connect_radio

      @hoods.each do |hood|
        save_state(hood) if hood.apply
      end
      true
    rescue error
      # some of the presses may have been sent before the failure
      @hoods.each { |hood| save_state(hood) }
      radio_failed(error)
      false
    end

    protected def started_commissioning_mode : Nil
      payload = Matter::SetupPayload::QRCode.generate_qr_code(discriminator, setup_pin, vendor_id, product_id,
        capabilities: Matter::SetupPayload::QRCode::DiscoveryCapability::OnNetwork)
      puts "Matter QR payload: #{payload}"
      puts "Matter manual pairing code: #{Matter::SetupPayload.generate_manual_code(discriminator, setup_pin)}"
      STDOUT.flush
    end

    # Bumps ConfigurationVersion when the endpoints or their structure differ from
    # the last run. They're rebuilt from the configuration before the bridge
    # starts, when the library doesn't count changes itself. Returns true when it
    # bumped, a new bridge has nothing for controllers to read again.
    def record_structure : Bool
      fingerprint = "#{STRUCTURE_REVISION}:#{bridged_endpoints.join(',')}"
      stored = @bridge_storage.read(STORAGE_COLLECTION, "structure").try { |record| record["fingerprint"]?.as?(String) }
      return false if stored == fingerprint

      basic_info.increase_configuration_version if stored
      @bridge_storage.write(STORAGE_COLLECTION, "structure", Matter::Storage::Document{"fingerprint" => fingerprint})
      !stored.nil?
    end

    protected def on_started : Nil
      if record_structure
        Log.info { "Bridge structure changed, ConfigurationVersion is now #{basic_info.configuration_version}" }
      end

      done = Channel(Nil).new
      @worker_done = done
      spawn(name: "elica radio") do
        work
      ensure
        done.close
      end
    end

    private def work : Nil
      until @stopping.closed?
        ready = process
        select
        when @stopping.receive?
          break
        when @wake.receive
        when timeout(ready ? 1.hour : @radio_retry)
        end
      end
    end

    private def connect_radio : Bool
      @radio.connect
      @radio_ready = true
      @radio_failure = nil
      with_protocol_lock { @hoods.each(&.ready=(true)) }
      Log.info { "Radio ready, #{@radio.description}" }
      true
    rescue error
      radio_failed(error)
      false
    end

    # The rangehoods go back to what they were last sent, and stop responding
    # until the radio is set up again.
    private def radio_failed(error : Exception) : Nil
      @radio_ready = false
      @radio.close
      with_protocol_lock do
        @hoods.each do |hood|
          hood.ready = false
          hood.publish
        end
      end

      message = error.message || error.class.name
      if message != @radio_failure
        Log.warn { "Radio unavailable, #{@radio.description}. #{message}. Trying again every #{@radio_retry.total_seconds.to_i} seconds" }
        @radio_failure = message
      end
    end

    # Every bridged endpoint with the device it belongs to, in endpoint order
    private def bridged_endpoints : Array(String)
      endpoint_ids.sort.compact_map do |id|
        node.endpoint!(id).get_cluster(Info).try { |info| "#{id}=#{info.unique_id}" }
      end
    end

    # The library restores endpoints from storage. Rebind them by the
    # rangehood's ID, so a rangehood keeps its endpoints when it is renamed or
    # moved, or when other rangehoods come and go.
    private def configure_hoods(config : Config) : Nil
      wanted = Set(String).new
      config.rangehoods.each { |entry| wanted << entry.fan_unique_id << entry.light_unique_id }

      restored = {} of String => Matter::Endpoint
      endpoint_ids.each do |id|
        endpoint = node.endpoint!(id)
        next unless info = endpoint.get_cluster(Info)

        if wanted.includes?(info.unique_id)
          restored[info.unique_id] = endpoint
        else
          remove_endpoint(id, notify_subscribers: false)
        end
      end

      player = WavePlayer.new(@radio, config.radio.polarity, config.radio.wave_bit_order, config.radio.symbol_us)
      config.rangehoods.each do |entry|
        fan = restored[entry.fan_unique_id]? || add_endpoint(:fan, new_endpoint_id,
          parent_endpoint: AGGREGATOR_ENDPOINT, name: entry.fan_label, unique_id: entry.fan_unique_id)
        light = restored[entry.light_unique_id]? || add_endpoint(:light, new_endpoint_id,
          parent_endpoint: AGGREGATOR_ENDPOINT, name: entry.light_label, unique_id: entry.light_unique_id)

        hood = Hood.new(entry, entry.control(player), load_state(entry),
          fan.get_cluster!(FanSpeed), fan.get_cluster!(OnOff), fan.get_cluster!(Info),
          light.get_cluster!(OnOff), light.get_cluster!(Info), self)
        @hoods << hood
        Log.info { "Configured rangehood #{hood.description}, fan on Matter endpoint #{fan.number} and light on #{light.number}" }
      end

      forget_states(config)
    end

    # An endpoint number no device has had before. The library reuses a removed
    # endpoint's number, and a controller would take a new device on it for
    # the removed one, so the highest number handed out is stored.
    private def new_endpoint_id : UInt16
      stored = @bridge_storage.read(STORAGE_COLLECTION, "endpoints").try { |record| record["next"]?.as?(Int64) }
      id = {stored.try(&.to_u16) || FIRST_HOOD_ENDPOINT, endpoint_ids.max + 1}.max
      @bridge_storage.write(STORAGE_COLLECTION, "endpoints", Matter::Storage::Document{"next" => id.to_i64 + 1})
      id
    end

    private def state_key(entry : HoodConfig) : String
      "state-#{entry.fan_unique_id}"
    end

    private def load_state(entry : HoodConfig) : Hood::State
      record = @bridge_storage.read(STORAGE_COLLECTION, state_key(entry)) || return Hood::State.new
      Hood::State.new(record["light"]?.as?(Bool) || false,
        (record["fan_step"]?.as?(Int64) || 0_i64).to_i, (record["resume_step"]?.as?(Int64) || 1_i64).to_i)
    end

    private def save_state(hood : Hood) : Nil
      state = hood.state
      @bridge_storage.write(STORAGE_COLLECTION, state_key(hood.config), Matter::Storage::Document{
        "light" => state.light, "fan_step" => state.fan_step.to_i64, "resume_step" => state.resume_step.to_i64,
      })
    end

    private def forget_states(config : Config) : Nil
      kept = config.rangehoods.map { |entry| state_key(entry) }
      @bridge_storage.ids(STORAGE_COLLECTION).each do |id|
        @bridge_storage.delete(STORAGE_COLLECTION, id) if id.starts_with?("state-") && !kept.includes?(id)
      end
    end

    private def load_identity(storage : Matter::Storage::Backend) : Identity
      if record = storage.read(STORAGE_COLLECTION, "identity")
        return Identity.new(record["discriminator"].as(Int64).to_u16, record["pin"].as(Int64).to_u32,
          record["unique_id"].as(String))
      end

      identity = Identity.new(Matter::SetupPayload.generate_random_discriminator,
        Matter::SetupPayload.generate_random_pin, Matter::SetupPayload.generate_unique_id)
      storage.write(STORAGE_COLLECTION, "identity", Matter::Storage::Document{
        "discriminator" => identity.discriminator.to_i64, "pin" => identity.pin.to_i64,
        "unique_id" => identity.unique_id,
      })
      identity
    end
  end
end
