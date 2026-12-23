module TuyaMatter
  class Bridge < Matter::Device
    AGGREGATOR_ENDPOINT = 1_u16
    DEFAULT_POLL        = 30.seconds

    # Bump when a release changes an existing endpoint template's device types,
    # clusters, features or fixed attributes, so controllers read the bridge again
    STRUCTURE_REVISION = 1

    private alias Info = Matter::Cluster::BridgedDeviceBasicInformation
    private record Identity, discriminator : UInt16, pin : UInt32, unique_id : String

    endpoint AGGREGATOR_ENDPOINT, device_type: Matter::DeviceType::AGGREGATOR

    endpoint_template :power_switch,
      device_type: [Matter::DeviceType::ON_OFF_PLUG_IN_UNIT, Matter::DeviceType::BRIDGED_NODE],
      parameters: {name: String, unique_id: String} do
      cluster PowerSwitch
      cluster Matter::Cluster::Identify
      cluster Matter::Cluster::Groups
      cluster Info, product_name: "Tuya Power Switch", node_label: name,
        unique_id: unique_id, reachable: false
    end

    endpoint_template :pool_heat_pump,
      device_type: [Matter::DeviceType::THERMOSTAT, Matter::DeviceType::BRIDGED_NODE],
      parameters: {name: String, unique_id: String} do
      cluster PoolHeatPump,
        occupied_heating_setpoint: 2800_i16,
        occupied_cooling_setpoint: 2800_i16,
        abs_min_heat_setpoint_limit: PoolHeatPump::MIN_SETPOINT,
        abs_max_heat_setpoint_limit: PoolHeatPump::MAX_SETPOINT,
        abs_min_cool_setpoint_limit: PoolHeatPump::MIN_SETPOINT,
        abs_max_cool_setpoint_limit: PoolHeatPump::MAX_SETPOINT,
        min_heat_setpoint_limit: PoolHeatPump::MIN_SETPOINT,
        max_heat_setpoint_limit: PoolHeatPump::MAX_SETPOINT,
        min_cool_setpoint_limit: PoolHeatPump::MIN_SETPOINT,
        max_cool_setpoint_limit: PoolHeatPump::MAX_SETPOINT
      cluster Matter::Cluster::Identify
      cluster Matter::Cluster::Groups
      cluster Info, product_name: "Tuya Pool Heat Pump", node_label: name,
        unique_id: unique_id, reachable: false
    end

    @identity : Identity
    @bridge_storage : Matter::Storage::Backend
    @accessories = {} of Accessory => DeviceConfig
    @stop_polling = Channel(Nil).new
    @poll_workers = [] of Channel(Nil)
    @shutdown_started = Atomic(Bool).new(false)

    def initialize(config : Config, storage : Matter::Storage::Backend,
                   *, port : Int32 = DEFAULT_PORT, ip_addresses : Array(Socket::IPAddress)? = nil,
                   @poll_interval : Time::Span = DEFAULT_POLL)
      storage.open
      @bridge_storage = storage
      @identity = load_identity(storage)
      super(storage, ip_addresses: ip_addresses, port: port)
      configure_accessories(config.devices)
    end

    def device_name : String
      "Tuya Matter Bridge"
    end

    def primary_device_type_id : UInt32
      Matter::DeviceType::ROOT_NODE
    end

    def vendor_id : UInt16
      Matter::SetupPayload::TEST_VENDOR_ID_MINIMUM
    end

    def product_id : UInt16
      0xE002_u16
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
        @stop_polling.close
        @poll_workers.each(&.receive?)
        @accessories.each_key(&.disconnect)
      ensure
        super
      end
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
      # A device configured as another kind can get the endpoint number it had.
      # Switches are left unmarked to match what earlier releases stored.
      endpoints = endpoint_ids.sort.map do |id|
        node.endpoint!(id).get_cluster(PoolHeatPump) ? "#{id}:pool_heat_pump" : id.to_s
      end
      fingerprint = "#{STRUCTURE_REVISION}:#{endpoints.join(',')}"
      stored = @bridge_storage.read("tuya_matter", "structure").try { |record| record["fingerprint"]?.as?(String) }
      return false if stored == fingerprint

      basic_info.increase_configuration_version if stored
      @bridge_storage.write("tuya_matter", "structure", Matter::Storage::Document{"fingerprint" => fingerprint})
      !stored.nil?
    end

    protected def on_started : Nil
      if record_structure
        Log.info { "Bridge structure changed, ConfigurationVersion is now #{basic_info.configuration_version}" }
      end
      versions = {} of Tuple(String, String) => Tuya::Version
      discovery_done = discover_versions(versions) if @accessories.values.any?(&.version.nil?)

      @accessories.each do |accessory, config|
        done = Channel(Nil).new
        @poll_workers << done
        spawn do
          discovery_done.try(&.receive?) if config.version.nil?
          poll(accessory, versions[{config.device_id, config.ip}]?)
        ensure
          done.close
        end
      end
    end

    private def discover_versions(versions : Hash(Tuple(String, String), Tuya::Version)) : Channel(Nil)
      done = Channel(Nil).new
      @poll_workers << done
      spawn do
        Tuya::Discovery.scan(2.seconds).each do |device|
          versions[{device.id, device.ip}] = device.version
        end
      rescue error : Tuya::Error
        Log.debug { "Tuya discovery unavailable (#{error.message})" }
      ensure
        done.close
      end
      done
    end

    private def poll(accessory : Accessory, announced_version : Tuya::Version?) : Nil
      until @stop_polling.closed?
        accessory.refresh(announced_version)
        select
        when @stop_polling.receive?
          break
        when timeout(@poll_interval)
        end
      end
    end

    # The library restores endpoint templates from storage. Rebind them by
    # device identity so edits to the order of the config keep endpoint IDs.
    private def configure_accessories(configs : Array(DeviceConfig)) : Nil
      configured = configs.to_h { |entry| {entry.unique_id, entry} }
      endpoint_ids.each do |id|
        endpoint = node.endpoint!(id)
        next unless info = endpoint.get_cluster(Info)

        entry = configured[info.unique_id]?
        if entry && bind_accessory(endpoint, info, entry)
          configured.delete(info.unique_id)
        else
          # No longer configured, or configured as another kind of device
          remove_endpoint(id, notify_subscribers: false)
        end
      end

      configured.each_value do |entry|
        template = entry.is_a?(HeatPumpConfig) ? :pool_heat_pump : :power_switch
        endpoint = add_endpoint(template, parent_endpoint: AGGREGATOR_ENDPOINT,
          name: entry.label, unique_id: entry.unique_id)
        bind_accessory(endpoint, endpoint.get_cluster!(Info), entry)
      end
    end

    # Returns false when the endpoint is for another kind of device
    private def bind_accessory(endpoint : Matter::Endpoint, info : Info, entry : DeviceConfig) : Bool
      case entry
      when SwitchConfig
        return false unless switch = endpoint.get_cluster(PowerSwitch)
        switch.attach(entry, info, self)
        @accessories[switch] = entry
      when HeatPumpConfig
        return false unless heat_pump = endpoint.get_cluster(PoolHeatPump)
        heat_pump.attach(entry, info, self)
        @accessories[heat_pump] = entry
      else
        return false
      end
      info.node_label = entry.label
      true
    end

    private def load_identity(storage : Matter::Storage::Backend) : Identity
      if record = storage.read("tuya_matter", "identity")
        return Identity.new(record["discriminator"].as(Int64).to_u16, record["pin"].as(Int64).to_u32,
          record["unique_id"].as(String))
      end

      identity = Identity.new(Matter::SetupPayload.generate_random_discriminator,
        Matter::SetupPayload.generate_random_pin, Matter::SetupPayload.generate_unique_id)
      storage.write("tuya_matter", "identity", Matter::Storage::Document{
        "discriminator" => identity.discriminator.to_i64, "pin" => identity.pin.to_i64,
        "unique_id" => identity.unique_id,
      })
      identity
    end
  end
end
