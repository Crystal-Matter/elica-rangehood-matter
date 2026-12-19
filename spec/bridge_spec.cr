require "./spec_helper"

private alias Info = Matter::Cluster::BridgedDeviceBasicInformation
private alias OnOff = Matter::Cluster::OnOff
private alias FanControl = Matter::Cluster::FanControl
private alias FanMode = Matter::Cluster::FanControl::FanMode
private alias Status = Matter::InteractionModel::Status
private alias Bridge = Elica::Rangehood::Bridge
private alias FanSpeed = Elica::Rangehood::FanSpeed

# Each button gets a code of its own, so the presses can be told apart
private CODES = {"toggle_light" => "1", "fan_up" => "2", "fan_down" => "3", "fan_off" => "4"}

# A radio that records the button presses sent through it
private class FakeRadio < Elica::Rangehood::Radio
  getter presses = [] of String
  getter connects = 0
  property? broken = false
  # fails after this many more packets
  property fail_after : Int32? = nil

  @frames : Hash(Bytes, String)

  def initialize
    recorder = Recorder.new
    player = WavePlayer.new(recorder)
    @frames = CODES.to_h do |name, code|
      recorder.packets.clear
      player.play(CAME::Frame.new(code, 4).pulses, 1)
      {recorder.packets.first, name}
    end
  end

  def description : String
    "fake radio"
  end

  def connect : Nil
    raise IO::Error.new("No such device") if broken?
    @connects += 1
  end

  def close : Nil
  end

  def transmit(data : Slice(UInt8))
    raise IO::Error.new("SPI transfer failed") if broken?
    if remaining = @fail_after
      raise IO::Error.new("TX timeout") if remaining <= 0
      @fail_after = remaining - 1
    end
    @presses << @frames[data.dup]
  end

  private class Recorder
    include RadioTransmitter
    getter packets = [] of Bytes

    def transmit(data : Slice(UInt8))
      @packets << data.dup
    end
  end
end

private def entry(id : String, name : String)
  {id: id, name: name, repeats: 1, code_bits: 4, toggle_light: CODES["toggle_light"], fan_up: CODES["fan_up"],
   fan_down: CODES["fan_down"], fan_off: CODES["fan_off"]}
end

private def config_for(*hoods : {String, String}) : Elica::Rangehood::Config
  Elica::Rangehood::Config.parse({rangehood: hoods.map { |(id, name)| entry(id, name) }.to_a}.to_json)
end

private def bridge_for(config : Elica::Rangehood::Config, radio : FakeRadio = FakeRadio.new,
                       storage : Matter::Storage::Backend = Matter::Storage::Memory.new) : Bridge
  Bridge.new(config, storage, radio, port: 0, ip_addresses: [Socket::IPAddress.new("127.0.0.1", 0)])
end

private def endpoint_named(bridge : Bridge, name : String) : Matter::Endpoint
  bridge.endpoint_ids.each do |id|
    endpoint = bridge.node.endpoint!(id)
    return endpoint if endpoint.get_cluster(Info).try(&.node_label) == name
  end
  raise "no device named #{name}"
end

private def fan(bridge : Bridge, name : String = "Rangehood") : FanSpeed
  endpoint_named(bridge, name).get_cluster!(FanSpeed)
end

private def fan_power(bridge : Bridge, name : String = "Rangehood") : OnOff
  endpoint_named(bridge, name).get_cluster!(OnOff)
end

private def light(bridge : Bridge, name : String = "Rangehood") : OnOff
  endpoint_named(bridge, "#{name} Light").get_cluster!(OnOff)
end

# Writes like a controller would, then lets the worker send what's wanted
private def write(bridge : Bridge, cluster : Matter::Cluster::Base, attribute : UInt32, value) : Status
  status = bridge.with_protocol_lock { cluster.write_attribute(attribute, TLV::Any.new(value)) }
  bridge.process
  status
end

private def command(bridge : Bridge, cluster : Matter::Cluster::Base, id : UInt32) : Status
  status = bridge.with_protocol_lock { cluster.invoke_command(id) }
  bridge.process
  status
end

private def percent(bridge : Bridge, value : UInt8) : Status
  write(bridge, fan(bridge), FanControl::ATTR_PERCENT_SETTING, value)
end

private KITCHEN = {"kitchen", "Rangehood"}
private ISLAND  = {"island", "Island"}

describe Elica::Rangehood::Bridge do
  it "bridges each rangehood as a fan and a light" do
    bridge = bridge_for(config_for(KITCHEN, ISLAND))
    aggregator = bridge.node.endpoint!(1_u16)
    aggregator.device_types.map(&.device_type_id.id).should eq([Matter::DeviceType::AGGREGATOR])
    aggregator.descriptor.parts_list.should eq([2_u16, 3_u16, 4_u16, 5_u16])

    fan_endpoint = bridge.node.endpoint!(2_u16)
    fan_endpoint.parent_endpoint_id.should eq(1_u16)
    fan_endpoint.device_types.map(&.device_type_id.id).should eq([Matter::DeviceType::FAN, Matter::DeviceType::BRIDGED_NODE])
    fan_endpoint.get_cluster!(Info).node_label.should eq("Rangehood")
    fan_endpoint.get_cluster!(Info).reachable?.should be_false
    fan_endpoint.get_cluster!(FanSpeed).feature_map.step?.should be_true

    light_endpoint = bridge.node.endpoint!(3_u16)
    light_endpoint.device_types.map(&.device_type_id.id).should eq([Matter::DeviceType::ON_OFF_LIGHT, Matter::DeviceType::BRIDGED_NODE])
    light_endpoint.get_cluster!(Info).node_label.should eq("Rangehood Light")

    bridge.node.endpoint!(4_u16).get_cluster!(Info).node_label.should eq("Island")
    bridge.node.endpoint!(5_u16).get_cluster!(Info).node_label.should eq("Island Light")
  ensure
    bridge.try &.shutdown!
  end

  it "responds once the radio is set up" do
    radio = FakeRadio.new
    bridge = bridge_for(config_for(KITCHEN), radio)
    bridge.process.should be_true
    radio.connects.should eq(1)
    endpoint_named(bridge, "Rangehood").get_cluster!(Info).reachable?.should be_true
    endpoint_named(bridge, "Rangehood Light").get_cluster!(Info).reachable?.should be_true
    radio.presses.should be_empty
  ensure
    bridge.try &.shutdown!
  end

  it "toggles the light only when the wanted state changes" do
    radio = FakeRadio.new
    bridge = bridge_for(config_for(KITCHEN), radio)
    bridge.process

    command(bridge, light(bridge), OnOff::CMD_OFF).should eq(Status.success)
    command(bridge, light(bridge), OnOff::CMD_ON).should eq(Status.success)
    command(bridge, light(bridge), OnOff::CMD_ON).should eq(Status.success)
    light(bridge).on?.should be_true
    command(bridge, light(bridge), OnOff::CMD_TOGGLE).should eq(Status.success)
    light(bridge).on?.should be_false

    radio.presses.should eq(["toggle_light", "toggle_light"])
  ensure
    bridge.try &.shutdown!
  end

  it "maps fan percentages to quarter steps, and zero to the off button" do
    radio = FakeRadio.new
    bridge = bridge_for(config_for(KITCHEN), radio)
    bridge.process

    percent(bridge, 10_u8).should eq(Status.success)
    fan(bridge).percent_current.should eq(25)
    fan(bridge).fan_mode.should eq(FanMode::Low)
    fan_power(bridge).on?.should be_true

    percent(bridge, 70_u8)
    fan(bridge).percent_setting.should eq(75)
    fan(bridge).fan_mode.should eq(FanMode::High)

    percent(bridge, 20_u8)
    percent(bridge, 0_u8)
    percent(bridge, 0_u8)

    radio.presses.should eq(["fan_up", "fan_up", "fan_up", "fan_down", "fan_down", "fan_off"])
    fan(bridge).fan_mode.should eq(FanMode::Off)
    fan_power(bridge).on?.should be_false
  ensure
    bridge.try &.shutdown!
  end

  it "maps fan modes to speeds 1, 2 and 4" do
    radio = FakeRadio.new
    bridge = bridge_for(config_for(KITCHEN), radio)
    bridge.process

    write(bridge, fan(bridge), FanControl::ATTR_FAN_MODE, FanMode::Medium.value).should eq(Status.success)
    fan(bridge).percent_current.should eq(50)
    write(bridge, fan(bridge), FanControl::ATTR_FAN_MODE, FanMode::High.value)
    fan(bridge).percent_current.should eq(100)
    write(bridge, fan(bridge), FanControl::ATTR_FAN_MODE, FanMode::Low.value)
    write(bridge, fan(bridge), FanControl::ATTR_FAN_MODE, FanMode::Off.value)
    fan(bridge).percent_current.should eq(0)
    fan_power(bridge).on?.should be_false

    radio.presses.should eq(["fan_up", "fan_up", "fan_up", "fan_up", "fan_down", "fan_down", "fan_down", "fan_off"])

    # Auto isn't in the fan's mode sequence
    write(bridge, fan(bridge), FanControl::ATTR_FAN_MODE, FanMode::Auto.value).should_not eq(Status.success)
    fan(bridge).fan_mode.should eq(FanMode::Off)
  ensure
    bridge.try &.shutdown!
  end

  it "steps the fan up and down" do
    radio = FakeRadio.new
    bridge = bridge_for(config_for(KITCHEN), radio)
    bridge.process
    up = FanControl::StepRequest.new(FanControl::StepDirection::Increase)
    down = FanControl::StepRequest.new(FanControl::StepDirection::Decrease)

    2.times do
      bridge.with_protocol_lock { fan(bridge).step(up).should eq(Status.success) }
      bridge.process
    end
    fan(bridge).percent_current.should eq(50)
    bridge.with_protocol_lock { fan(bridge).step(down).should eq(Status.success) }
    bridge.process
    fan(bridge).percent_current.should eq(25)

    radio.presses.should eq(["fan_up", "fan_up", "fan_down"])
  ensure
    bridge.try &.shutdown!
  end

  it "returns to the last speed when the fan is switched back on" do
    radio = FakeRadio.new
    bridge = bridge_for(config_for(KITCHEN), radio)
    bridge.process

    percent(bridge, 70_u8)
    command(bridge, fan_power(bridge), OnOff::CMD_OFF).should eq(Status.success)
    fan(bridge).fan_mode.should eq(FanMode::Off)
    fan(bridge).percent_current.should eq(0)
    command(bridge, fan_power(bridge), OnOff::CMD_ON).should eq(Status.success)

    radio.presses.should eq(["fan_up", "fan_up", "fan_up", "fan_off", "fan_up", "fan_up", "fan_up"])
    fan_power(bridge).on?.should be_true
    fan(bridge).percent_current.should eq(75)

    # the deprecated On mode means the same
    command(bridge, fan_power(bridge), OnOff::CMD_OFF)
    write(bridge, fan(bridge), FanControl::ATTR_FAN_MODE, FanMode::On.value).should eq(Status.success)
    fan(bridge).percent_current.should eq(75)
    fan(bridge).fan_mode.should eq(FanMode::High)
  ensure
    bridge.try &.shutdown!
  end

  it "sends only the difference when several changes arrive before the radio is free" do
    radio = FakeRadio.new
    bridge = bridge_for(config_for(KITCHEN), radio)
    bridge.process

    bridge.with_protocol_lock do
      fan(bridge).write_attribute(FanControl::ATTR_PERCENT_SETTING, TLV::Any.new(100_u8))
      fan(bridge).write_attribute(FanControl::ATTR_PERCENT_SETTING, TLV::Any.new(50_u8))
      light(bridge).invoke_command(OnOff::CMD_ON)
      light(bridge).invoke_command(OnOff::CMD_OFF)
    end
    fan(bridge).percent_current.should eq(50)
    radio.presses.should be_empty

    bridge.process
    radio.presses.should eq(["fan_up", "fan_up"])
  ensure
    bridge.try &.shutdown!
  end

  it "keeps rangehoods apart" do
    radio = FakeRadio.new
    bridge = bridge_for(config_for(KITCHEN, ISLAND), radio)
    bridge.process

    command(bridge, light(bridge, "Island"), OnOff::CMD_ON)
    write(bridge, fan(bridge, "Island"), FanControl::ATTR_PERCENT_SETTING, 25_u8)

    light(bridge, "Island").on?.should be_true
    light(bridge).on?.should be_false
    fan(bridge).percent_current.should eq(0)
    radio.presses.should eq(["toggle_light", "fan_up"])
  ensure
    bridge.try &.shutdown!
  end

  it "refuses changes and stops responding while the radio is missing" do
    radio = FakeRadio.new
    radio.broken = true
    bridge = bridge_for(config_for(KITCHEN), radio)
    bridge.process.should be_false
    endpoint_named(bridge, "Rangehood").get_cluster!(Info).reachable?.should be_false

    percent(bridge, 50_u8).should eq(Status.failure)
    fan(bridge).percent_current.should eq(0)
    fan(bridge).fan_mode.should eq(FanMode::Off)
    command(bridge, light(bridge), OnOff::CMD_ON)
    light(bridge).on?.should be_false
    command(bridge, fan_power(bridge), OnOff::CMD_ON)
    fan_power(bridge).on?.should be_false

    radio.broken = false
    bridge.process.should be_true
    endpoint_named(bridge, "Rangehood").get_cluster!(Info).reachable?.should be_true
    radio.presses.should be_empty

    percent(bridge, 50_u8).should eq(Status.success)
    radio.presses.should eq(["fan_up", "fan_up"])
  ensure
    bridge.try &.shutdown!
  end

  it "goes back to what was last sent when a transmission fails" do
    radio = FakeRadio.new
    bridge = bridge_for(config_for(KITCHEN), radio)
    bridge.process
    percent(bridge, 25_u8)
    command(bridge, light(bridge), OnOff::CMD_ON)

    radio.fail_after = 0
    percent(bridge, 100_u8).should eq(Status.success)
    fan(bridge).percent_current.should eq(25)
    fan(bridge).fan_mode.should eq(FanMode::Low)
    light(bridge).on?.should be_true
    endpoint_named(bridge, "Rangehood").get_cluster!(Info).reachable?.should be_false

    # the radio is set up again on the next pass, and nothing is sent by itself
    radio.fail_after = nil
    bridge.process.should be_true
    radio.connects.should eq(2)
    endpoint_named(bridge, "Rangehood").get_cluster!(Info).reachable?.should be_true
    radio.presses.should eq(["fan_up", "toggle_light"])
  ensure
    bridge.try &.shutdown!
  end

  it "keeps the rangehood's state across restarts" do
    storage = Matter::Storage::Memory.new
    radio = FakeRadio.new
    bridge = bridge_for(config_for(KITCHEN), radio, storage)
    bridge.process
    percent(bridge, 75_u8)
    command(bridge, light(bridge), OnOff::CMD_ON)
    command(bridge, fan_power(bridge), OnOff::CMD_OFF)
    bridge.shutdown!

    radio = FakeRadio.new
    bridge = bridge_for(config_for(KITCHEN), radio, storage)
    bridge.process
    light(bridge).on?.should be_true
    fan(bridge).fan_mode.should eq(FanMode::Off)
    radio.presses.should be_empty

    command(bridge, fan_power(bridge), OnOff::CMD_ON)
    fan(bridge).percent_current.should eq(75)
    command(bridge, light(bridge), OnOff::CMD_OFF)
    radio.presses.should eq(["fan_up", "fan_up", "fan_up", "toggle_light"])
  ensure
    bridge.try &.shutdown!
  end

  it "keeps endpoints when rangehoods are reordered or renamed, and never reuses a number" do
    storage = Matter::Storage::Memory.new
    bridge = bridge_for(config_for(KITCHEN, ISLAND), storage: storage)
    endpoint_named(bridge, "Island").number.should eq(4_u16)
    bridge.shutdown!

    bridge = bridge_for(config_for({"island", "Bench"}, KITCHEN), storage: storage)
    endpoint_named(bridge, "Bench").number.should eq(4_u16)
    endpoint_named(bridge, "Bench Light").number.should eq(5_u16)
    endpoint_named(bridge, "Rangehood").number.should eq(2_u16)
    bridge.shutdown!

    bridge = bridge_for(config_for(KITCHEN), storage: storage)
    bridge.endpoint_ids.sort.should eq([1_u16, 2_u16, 3_u16])
    bridge.shutdown!

    bridge = bridge_for(config_for(KITCHEN, {"laundry", "Laundry"}), storage: storage)
    endpoint_named(bridge, "Laundry").number.should eq(6_u16)
    endpoint_named(bridge, "Laundry Light").number.should eq(7_u16)
  ensure
    bridge.try &.shutdown!
  end

  it "bumps ConfigurationVersion when the rangehoods change" do
    storage = Matter::Storage::Memory.new
    bridge = bridge_for(config_for(KITCHEN), storage: storage)
    bridge.record_structure.should be_false
    version = bridge.basic_info.configuration_version
    bridge.shutdown!

    bridge = bridge_for(config_for(KITCHEN), storage: storage)
    bridge.record_structure.should be_false
    bridge.shutdown!

    bridge = bridge_for(config_for(KITCHEN, ISLAND), storage: storage)
    bridge.record_structure.should be_true
    bridge.basic_info.configuration_version.should eq(version + 1)
  ensure
    bridge.try &.shutdown!
  end

  it "keeps its pairing code across restarts" do
    storage = Matter::Storage::Memory.new
    bridge = bridge_for(config_for(KITCHEN), storage: storage)
    pin, discriminator = bridge.setup_pin, bridge.discriminator
    bridge.shutdown!

    bridge = bridge_for(config_for(KITCHEN), storage: storage)
    bridge.setup_pin.should eq(pin)
    bridge.discriminator.should eq(discriminator)
  ensure
    bridge.try &.shutdown!
  end
end
