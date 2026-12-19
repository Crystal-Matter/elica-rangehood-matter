module Elica::Rangehood
  # The rangehood's fan speed. The remote steps through four speeds, so a
  # percentage rounds up to the next quarter and Low, Medium and High are
  # speeds 1, 2 and 4.
  class FanSpeed < Matter::Cluster::FanControl
    private alias Status = Matter::InteractionModel::Status

    STEPS        =     4
    STEP_PERCENT = 25_u8

    FORWARDED_ATTRIBUTES = {ATTR_FAN_MODE, ATTR_PERCENT_SETTING}

    @hood : Hood?

    def initialize(endpoint_id : Matter::DataType::EndpointNumber)
      super(endpoint_id,
        feature_map: Feature::Step,
        fan_mode_sequence: FanModeSequence::OffLowMedHigh,
        step_percent: STEP_PERCENT)
    end

    def attach(hood : Hood) : Nil
      @hood = hood
    end

    def self.step_for(percent : UInt8) : Int32
      percent.zero? ? 0 : (percent.to_i - 1) // STEP_PERCENT + 1
    end

    def self.mode_for(step : Int32) : FanMode
      case step
      when 0 then FanMode::Off
      when 1 then FanMode::Low
      when 2 then FanMode::Medium
      else        FanMode::High
      end
    end

    # Shows a speed without asking the rangehood for it
    def report(step : Int32) : Nil
      percent = (step * STEP_PERCENT).to_u8
      self.fan_mode = FanSpeed.mode_for(step)
      self.percent_setting = percent
      self.percent_current = percent
    end

    def step(request : StepRequest) : Status
      status = super
      return status unless status.success?

      forward(FanSpeed.step_for(percent_setting || PERCENT_OFF))
    end

    protected def handle_write_attribute(attribute_id : UInt32, value : TLV::Any) : Status
      return super unless FORWARDED_ATTRIBUTES.includes?(attribute_id)

      status = super
      return status unless status.success?

      # a null percent setting means "no explicit speed", which the rangehood takes as off
      return forward(FanSpeed.step_for(percent_setting || PERCENT_OFF)) if attribute_id == ATTR_PERCENT_SETTING

      case fan_mode
      when .off?    then forward(0)
      when .low?    then forward(1)
      when .medium? then forward(2)
      when .high?   then forward(STEPS)
      else
        # On and Smart carry no speed: the speed the fan last ran at
        forward(nil)
      end
    end

    private def forward(step : Int32?) : Status
      hood = @hood
      hood && hood.request_fan(step) ? Status.success : Status.failure
    end
  end

  # One rangehood: a fan and a light, each a bridged Matter device.
  #
  # The remote is one way, so the rangehood's state is what the bridge last
  # sent it. Matter writes only record what's wanted, under the protocol lock.
  # The bridge's worker then sends the button presses that get there, because
  # a transmission takes too long to hold up other Matter requests.
  class Hood
    private alias Info = Matter::Cluster::BridgedDeviceBasicInformation
    private alias OnOff = Matter::Cluster::OnOff

    # What the rangehood is taken to be doing, kept across restarts
    record State, light : Bool = false, fan_step : Int32 = 0, resume_step : Int32 = 1

    getter config : HoodConfig

    @state : StateMachine
    @want_light : Bool
    @want_step : Int32
    @resume_step : Int32
    @publishing = false
    @ready = false

    def initialize(@config : HoodConfig, actuator : Actuator, saved : State,
                   @fan : FanSpeed, @fan_power : OnOff, @fan_info : Info,
                   @light : OnOff, @light_info : Info, @device : Bridge)
      @state = StateMachine.new(actuator, saved.light, saved.fan_step)
      @want_light = @state.light_on?
      @want_step = @state.fan_step
      @resume_step = @want_step > 0 ? @want_step : saved.resume_step.clamp(1, FanSpeed::STEPS)

      @fan_info.node_label = @config.fan_label
      @light_info.node_label = @config.light_label
      self.ready = false
      publish

      @fan.attach(self)
      @fan_power.on_state_changed { |state| request_fan(state ? nil : 0) unless @publishing }
      @light.on_state_changed { |state| request_light(state) unless @publishing }
    end

    def description : String
      "#{@config.id} #{@config.name.inspect}"
    end

    def state : State
      State.new(@state.light_on?, @state.fan_step, @resume_step)
    end

    def ready? : Bool
      @ready
    end

    # Whether the radio can reach the rangehood, which home apps show as
    # responding. Call under the protocol lock.
    def ready=(@ready : Bool) : Bool
      @fan_info.reachable = ready
      @light_info.reachable = ready
      ready
    end

    # Asks for a fan speed, or with nil the speed it last ran at. False when
    # the radio is down, when the request is dropped. Called under the protocol lock.
    def request_fan(step : Int32?) : Bool
      return refuse("fan") unless @ready

      target = (step || (@want_step > 0 ? @want_step : @resume_step)).clamp(0, FanSpeed::STEPS)
      @resume_step = target if target > 0
      if target != @want_step
        Log.info { "Rangehood #{description} fan speed #{@want_step} to #{target}" }
        @want_step = target
      end
      publish_wanted
      @device.wake
      true
    end

    # Called under the protocol lock
    def request_light(on : Bool) : Bool
      return refuse("light") unless @ready

      if on != @want_light
        Log.info { "Rangehood #{description} light #{on ? "on" : "off"}" }
        @want_light = on
      end
      publish_wanted
      @device.wake
      true
    end

    # Sends the button presses that take the rangehood to what's wanted.
    # Returns whether anything was sent, and raises when the radio fails.
    # Run by the bridge's worker, without the protocol lock.
    def apply : Bool
      sent = false
      loop do
        light, step = @device.with_protocol_lock { {@want_light, @want_step} }
        break if light == @state.light_on? && step == @state.fan_step

        @state.light = light
        @state.fan_step = step
        sent = true
      end
      sent
    end

    # Drops what was wanted and shows what the rangehood was last sent. Call
    # under the protocol lock.
    def publish : Nil
      @want_light = @state.light_on?
      @want_step = @state.fan_step
      publish_wanted
    end

    private def publish_wanted : Nil
      @publishing = true
      @light.on = @want_light if @light.on? != @want_light
      @fan_power.on = @want_step > 0 if @fan_power.on? != (@want_step > 0)
      @fan.report(@want_step)
    ensure
      @publishing = false
    end

    private def refuse(what : String) : Bool
      Log.warn { "Rangehood #{description} #{what} wasn't changed, the radio isn't available" }
      publish
      false
    end
  end
end
