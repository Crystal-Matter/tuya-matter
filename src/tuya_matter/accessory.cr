module TuyaMatter
  # A cluster that carries out Matter commands on a Tuya device
  module Accessory
    @connection : DeviceConnection?

    # Publish the device's physical state without issuing a control command.
    abstract def refresh(announced_version : Tuya::Version? = nil) : Nil

    def disconnect : Nil
      @connection.try(&.close)
    end
  end
end
