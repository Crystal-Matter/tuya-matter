module TuyaMatter
  # Commands are acknowledged to Matter after the Tuya device acknowledges them.
  class PowerSwitch < Matter::Cluster::OnOff
    include Accessory

    private alias Status = Matter::InteractionModel::Status

    @config : SwitchConfig?

    def attach(config : SwitchConfig, info : Matter::Cluster::BridgedDeviceBasicInformation, device : Matter::Device) : Nil
      @config = config
      @connection = DeviceConnection.new(config, info, device, endpoint_id.number)
    end

    def on : Status
      write_power(true)
    end

    def off : Status
      write_power(false)
    end

    def toggle : Status
      write_power(nil)
    end

    def refresh(announced_version : Tuya::Version? = nil) : Nil
      @connection.try(&.poll(announced_version, ->read_power(Tuya::Client)) { |state| self.on_off = state })
    end

    private def read_power(client : Tuya::Client) : Bool
      client.on?
    rescue error : KeyError
      raise error unless config = @config
      return false if config.assume_off_when_missing?

      raise KeyError.new("Status reply omitted power datapoint #{config.datapoint}")
    end

    private def write_power(desired : Bool?) : Status
      return Status.failure unless connection = @connection

      connection.command do |client|
        value = desired.nil? ? !read_power(client) : desired
        client.on = value
        self.on_off = value
        Status.success
      end
    end
  end
end
