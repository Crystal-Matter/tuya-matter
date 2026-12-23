module TuyaMatter
  # A pool heat pump as a Matter thermostat, whose local temperature is the
  # water flowing in from the pool.
  #
  # The heat pump has one setpoint and one pair of limits, those of its current
  # mode, so only the matching Matter setpoint can be changed. Its own auto mode
  # takes a single setpoint too, unlike Matter's, and is shown as heating.
  class PoolHeatPump < Matter::Cluster::Thermostat
    include Accessory

    private alias Status = Matter::InteractionModel::Status

    # The widest setpoint range to accept, in hundredths of a degree. The heat
    # pump's own limits narrow it.
    MIN_SETPOINT = 1200_i16
    MAX_SETPOINT = 4000_i16

    # How long the heat pump gets to load the setpoint and limits of a new mode
    private MODE_SETTLE_TIME = 2.seconds

    @faults = [] of String

    def attach(config : HeatPumpConfig, info : Matter::Cluster::BridgedDeviceBasicInformation, device : Matter::Device) : Nil
      @connection = DeviceConnection.new(config, info, device, endpoint_id.number)
    end

    def refresh(announced_version : Tuya::Version? = nil) : Nil
      read = ->(client : Tuya::Client) { Tuya::PoolHeatPump.new(client).status }
      @connection.try(&.poll(announced_version, read) { |state| report(state) })
    end

    # Both moves the setpoint in use, the only one the heat pump has. Steps are
    # rounded up to whole degrees, so a small one still moves it.
    def setpoint_raise_lower(request : SetpointRaiseLowerRequest) : Status
      amount = (request.amount / 10).round(:ties_away)
      amount = request.amount.sign if amount.zero?
      step = (amount * 10).clamp(-120, 120).to_i8
      mode = request.mode

      control_setpoint do |state|
        mode = cooling?(state) ? SetpointAdjustMode::Cool : SetpointAdjustMode::Heat if mode.both?
        {super(SetpointRaiseLowerRequest.new(mode, step)), mode.cool?}
      end
    end

    # The library validates and stores the value, then it goes to the heat pump
    protected def handle_write_attribute(attribute_id : UInt32, value : TLV::Any) : Status
      case attribute_id
      when ATTR_SYSTEM_MODE
        status = control do |pump|
          changed = super
          changed.success? ? write_mode(pump) : changed
        end
        refresh_soon if status.success?
        status
      when ATTR_OCCUPIED_HEATING_SETPOINT, ATTR_OCCUPIED_COOLING_SETPOINT
        control_setpoint { |_state| {super, attribute_id == ATTR_OCCUPIED_COOLING_SETPOINT} }
      when ATTR_MIN_HEAT_SETPOINT_LIMIT, ATTR_MAX_HEAT_SETPOINT_LIMIT,
           ATTR_MIN_COOL_SETPOINT_LIMIT, ATTR_MAX_COOL_SETPOINT_LIMIT
        # the heat pump sets its own limits
        Status.constraint_error
      else
        super
      end
    end

    # Runs a command, putting the attributes back unless it succeeds
    private def control(& : Tuya::PoolHeatPump -> Status) : Status
      return Status.failure unless connection = @connection

      mode, heating, cooling = system_mode, occupied_heating_setpoint, occupied_cooling_setpoint
      status = connection.command { |client| yield Tuya::PoolHeatPump.new(client) }
      unless status.success?
        self.system_mode = mode
        self.occupied_heating_setpoint = heating
        self.occupied_cooling_setpoint = cooling
      end
      status
    end

    # Reads the heat pump for its current mode, unit and limits, yields to change
    # the Matter setpoint, then sends that. The block returns the status of the
    # change and whether it was to the cooling setpoint.
    private def control_setpoint(& : Tuya::PoolHeatPump::State -> {Status, Bool}) : Status
      state = nil
      status = control do |pump|
        state = current = pump.status
        report(current)
        changed, cooling = yield current
        changed.success? ? write_setpoint(pump, current, cooling) : changed
      end
      # refused, so show what the heat pump has rather than what was last polled
      state.try { |current| report(current) } unless status.success?
      status
    end

    private def write_mode(pump : Tuya::PoolHeatPump) : Status
      case system_mode
      when .off?
        pump.on = false
      when .heat?
        pump.start(:heating)
      when .cool?
        return Status.constraint_error if pump.status.cooling_enabled? == false

        pump.start(:cold)
      else
        return Status.constraint_error
      end
      Status.success
    end

    private def write_setpoint(pump : Tuya::PoolHeatPump, state : Tuya::PoolHeatPump::State, cooling : Bool) : Status
      return Status.invalid_in_state unless cooling == cooling?(state)

      setpoint = cooling ? occupied_cooling_setpoint : occupied_heating_setpoint
      report_setpoint(cooling, centidegrees(pump.set_setpoint(setpoint / 100, state)))
      Status.success
    rescue ArgumentError
      Status.constraint_error
    end

    private def refresh_soon : Nil
      spawn do
        sleep MODE_SETTLE_TIME
        refresh
      end
    end

    private def report(state : Tuya::PoolHeatPump::State) : Nil
      cooling = cooling?(state)
      update_local_temperature(state.inlet_temperature.try { |celsius| centidegrees(celsius) })
      self.system_mode = if !state.on?
                           SystemMode::Off
                         elsif cooling
                           SystemMode::Cool
                         else
                           SystemMode::Heat
                         end
      report_limits(cooling, state)
      report_setpoint(cooling, centidegrees(state.setpoint))
      report_faults(state.faults)
    end

    private def report_setpoint(cooling : Bool, value : Int16) : Nil
      if cooling
        self.occupied_cooling_setpoint = value
      else
        self.occupied_heating_setpoint = value
      end
    end

    private def report_limits(cooling : Bool, state : Tuya::PoolHeatPump::State) : Nil
      return unless (minimum = state.min_setpoint) && (maximum = state.max_setpoint)

      low = centidegrees(minimum).clamp(MIN_SETPOINT, MAX_SETPOINT)
      high = centidegrees(maximum).clamp(MIN_SETPOINT, MAX_SETPOINT)
      return if low > high

      # each limit has to stay on its side of the other as they change
      if cooling
        self.min_cool_setpoint_limit = {low, min_cool_setpoint_limit}.min
        self.max_cool_setpoint_limit = high
        self.min_cool_setpoint_limit = low
      else
        self.min_heat_setpoint_limit = {low, min_heat_setpoint_limit}.min
        self.max_heat_setpoint_limit = high
        self.min_heat_setpoint_limit = low
      end
    end

    private def report_faults(faults : Array(String)) : Nil
      return if faults == @faults

      @faults = faults
      if faults.empty?
        Log.info { "Tuya #{@connection} has no faults" }
      else
        Log.warn { "Tuya #{@connection} reports #{faults.join(", ")}" }
      end
    end

    private def cooling?(state : Tuya::PoolHeatPump::State) : Bool
      state.mode.cold?
    end

    private def centidegrees(celsius : Float64) : Int16
      (celsius * 100).round.to_i16
    end
  end
end
