module TuyaMatter
  abstract class DeviceConfig
    include YAML::Serializable
    include YAML::Serializable::Strict

    getter ip : String
    getter device_id : String
    getter name : String?
    getter version : String?
    getter port : Int32 = Tuya::Client::DEFAULT_PORT

    @key : String

    # What to call the device in logs
    abstract def kind : String

    abstract def client(version : Tuya::Version, *, timeout : Time::Span = 5.seconds) : Tuya::Client

    protected abstract def default_name : String

    def version_override : Tuya::Version?
      @version.try { |version| Tuya::Version.parse(version) }
    end

    def label : String
      @name || "#{default_name} #{unique_id[0, 6]}"
    end

    def unique_id : String
      Digest::SHA256.hexdigest(@device_id)[0, 32]
    end

    def validate(path : String) : Nil
      raise ArgumentError.new("#{path}.ip must be an IP address") unless Socket::IPAddress.valid?(@ip)
      raise ArgumentError.new("#{path}.device_id must be nonempty") if @device_id.strip.empty?
      raise ArgumentError.new("#{path}.key must be 16 bytes") unless @key.bytesize == 16
      raise ArgumentError.new("#{path}.port must be between 1 and 65535") unless (1..65_535).includes?(@port)
      if (name = @name) && (name.strip.empty? || name.bytesize > 32)
        raise ArgumentError.new("#{path}.name must be nonempty and at most 32 bytes")
      end

      validate_version(path)
    end

    private def validate_version(path : String) : Nil
      version_override
    rescue ArgumentError
      raise ArgumentError.new("#{path}.version must be between 3.1 and 3.5")
    end
  end

  class SwitchConfig < DeviceConfig
    getter datapoint : Int32 = 1
    getter? assume_off_when_missing : Bool = true

    @query_datapoints : Array(Int32)?

    # An empty list means the same as leaving the setting out, which is what a
    # form saves for a list nobody filled in.
    def query_datapoints : Array(Int32)?
      @query_datapoints.try { |ids| ids unless ids.empty? }
    end

    def kind : String
      "switch"
    end

    def client(version : Tuya::Version, *, timeout : Time::Span = 5.seconds) : Tuya::Client
      query = query_datapoints || ([1, @datapoint].uniq if version.v32?)
      Tuya::Client.new(@ip, @device_id, @key, version: version, port: @port, timeout: timeout,
        on_datapoint: @datapoint, query_datapoints: query)
    end

    def validate(path : String) : Nil
      super
      raise ArgumentError.new("#{path}.datapoint must be between 1 and 255") unless (1..255).includes?(@datapoint)
      if (ids = query_datapoints) && (!ids.includes?(@datapoint) || ids.any? { |id| !(1..255).includes?(id) })
        raise ArgumentError.new("#{path}.query_datapoints must contain the switch datapoint and only IDs between 1 and 255")
      end
    end

    protected def default_name : String
      "Tuya Switch"
    end
  end

  class HeatPumpConfig < DeviceConfig
    def kind : String
      "pool heat pump"
    end

    def client(version : Tuya::Version, *, timeout : Time::Span = 5.seconds) : Tuya::Client
      Tuya::Client.new(@ip, @device_id, @key, version: version, port: @port, timeout: timeout,
        query_datapoints: (Tuya::PoolHeatPump::DATAPOINTS if version.v32?))
    end

    protected def default_name : String
      "Pool Heat Pump"
    end
  end

  class Config
    include YAML::Serializable
    include YAML::Serializable::Strict

    @[YAML::Field(key: "power_switch")]
    getter power_switches = [] of SwitchConfig

    @[YAML::Field(key: "pool_heat_pump")]
    getter pool_heat_pumps = [] of HeatPumpConfig

    def devices : Array(DeviceConfig)
      [*power_switches, *pool_heat_pumps] of DeviceConfig
    end

    def self.parse(yaml : String) : self
      config = from_yaml(yaml)
      device_ids = Set(String).new
      {"power_switch" => config.power_switches, "pool_heat_pump" => config.pool_heat_pumps}.each do |section, devices|
        devices.each_with_index do |device, index|
          path = "#{section}[#{index}]"
          device.validate(path)
          raise ArgumentError.new("#{path}.device_id is already configured") unless device_ids.add?(device.device_id)
        end
      end
      config
    rescue error : YAML::ParseException
      raise ArgumentError.new("Invalid YAML configuration at line #{error.line_number}, column #{error.column_number}")
    end
  end
end
