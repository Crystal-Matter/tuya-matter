require "spec"
require "log/spec"
require "../src/tuya_matter"
require "./support/heat_pump_fixture"

private alias Info = Matter::Cluster::BridgedDeviceBasicInformation
private alias Status = Matter::InteractionModel::Status
private alias Thermostat = Matter::Cluster::Thermostat

private def bridge_for(config, storage = Matter::Storage::Memory.new) : TuyaMatter::Bridge
  TuyaMatter::Bridge.new(TuyaMatter::Config.parse(config.to_json), storage, port: 0,
    ip_addresses: [Socket::IPAddress.new("127.0.0.1", 0)])
end

private def entry(port : Int32 = 6668)
  {ip: "127.0.0.1", device_id: "pump", key: HeatPumpFixture::KEY, port: port, name: "Pool", version: "3.3"}
end

private def with_pump(& : HeatPumpFixture, TuyaMatter::PoolHeatPump, Info ->)
  fixture = HeatPumpFixture.new
  bridge = bridge_for({pool_heat_pump: [entry(fixture.port)]})
  endpoint = bridge.node.endpoint!(2_u16)
  yield fixture, endpoint.get_cluster!(TuyaMatter::PoolHeatPump), endpoint.get_cluster!(Info)
ensure
  bridge.try &.shutdown!
  fixture.try &.close
end

private def write(pump : TuyaMatter::PoolHeatPump, attribute : UInt32, value) : Status
  pump.write_attribute(attribute, TLV::Any.new(value))
end

private def write_mode(pump : TuyaMatter::PoolHeatPump, mode : Thermostat::SystemMode) : Status
  write(pump, Thermostat::ATTR_SYSTEM_MODE, mode.value)
end

private def step(pump : TuyaMatter::PoolHeatPump, mode : Thermostat::SetpointAdjustMode, amount : Int8) : Status
  pump.setpoint_raise_lower(Thermostat::SetpointRaiseLowerRequest.new(mode, amount))
end

describe TuyaMatter::PoolHeatPump do
  it "bridges a heat pump as a thermostat" do
    with_pump do |fixture, pump, info|
      info.reachable?.should be_false
      pump.refresh
      info.reachable?.should be_true
      info.node_label.should eq("Pool")
      pump.local_temperature.should eq(2400)
      pump.system_mode.heat?.should be_true
      pump.occupied_heating_setpoint.should eq(3000)
      pump.min_heat_setpoint_limit.should eq(1800)
      pump.max_heat_setpoint_limit.should eq(4000)
      fixture.writes.should be_empty
    end
  end

  it "detects the protocol version" do
    fixture = HeatPumpFixture.new
    bridge = bridge_for({pool_heat_pump: [{ip: "127.0.0.1", device_id: "pump", key: HeatPumpFixture::KEY, port: fixture.port}]})
    endpoint = bridge.node.endpoint!(2_u16)
    endpoint.device_types.map(&.device_type_id.id).should eq([Matter::DeviceType::THERMOSTAT, Matter::DeviceType::BRIDGED_NODE])
    endpoint.get_cluster!(TuyaMatter::PoolHeatPump).refresh(Tuya::Version::V33)
    endpoint.get_cluster!(Info).reachable?.should be_true
  ensure
    bridge.try &.shutdown!
    fixture.try &.close
  end

  it "follows the setpoint and limits of each mode" do
    with_pump do |fixture, pump|
      pump.refresh
      write_mode(pump, :cool).should eq(Status.success)
      pump.refresh
      pump.system_mode.cool?.should be_true
      pump.occupied_cooling_setpoint.should eq(2600)
      pump.min_cool_setpoint_limit.should eq(1200)
      pump.max_cool_setpoint_limit.should eq(3000)

      write_mode(pump, :off).should eq(Status.success)
      write_mode(pump, :heat).should eq(Status.success)
      pump.refresh
      pump.occupied_heating_setpoint.should eq(3000)
      fixture.writes.should eq([%({"101":true,"102":"cold"}), %({"101":false}), %({"101":true,"102":"heating"})])
    end
  end

  it "refuses modes the heat pump doesn't have" do
    with_pump do |fixture, pump|
      pump.refresh
      write_mode(pump, :dry).should eq(Status.constraint_error)
      write_mode(pump, :auto).should eq(Status.constraint_error)
      fixture.set(dp123: false)
      write_mode(pump, :cool).should eq(Status.constraint_error)
      pump.system_mode.heat?.should be_true
      fixture.writes.should be_empty
    end
  end

  it "sets the setpoint to whole degrees" do
    with_pump do |fixture, pump|
      pump.refresh
      write(pump, Thermostat::ATTR_OCCUPIED_HEATING_SETPOINT, 2840_i16).should eq(Status.success)
      pump.occupied_heating_setpoint.should eq(2800)

      step(pump, :both, 5_i8).should eq(Status.success)
      pump.occupied_heating_setpoint.should eq(2900)
      step(pump, :heat, -3_i8).should eq(Status.success)
      pump.occupied_heating_setpoint.should eq(2800)
      fixture.writes.should eq([%({"104":28}), %({"104":29}), %({"104":28})])
    end
  end

  it "refuses setpoints outside the limits or for the other mode" do
    with_pump do |fixture, pump|
      pump.refresh
      cooling = pump.occupied_cooling_setpoint
      write(pump, Thermostat::ATTR_OCCUPIED_HEATING_SETPOINT, 1700_i16).should eq(Status.constraint_error)
      write(pump, Thermostat::ATTR_OCCUPIED_COOLING_SETPOINT, 2500_i16).should eq(Status.invalid_in_state)
      write(pump, Thermostat::ATTR_MAX_HEAT_SETPOINT_LIMIT, 3500_i16).should eq(Status.constraint_error)
      pump.occupied_heating_setpoint.should eq(3000)
      pump.occupied_cooling_setpoint.should eq(cooling)
      fixture.writes.should be_empty
    end
  end

  it "uses the unit and mode the heat pump has now, not those last polled" do
    with_pump do |fixture, pump|
      pump.refresh
      fixture.set(dp104: 86, dp106: "f", dp110: 104, dp111: 64)
      write(pump, Thermostat::ATTR_OCCUPIED_HEATING_SETPOINT, 2800_i16).should eq(Status.success)
      pump.occupied_heating_setpoint.should eq(2778)
      fixture.writes.should eq([%({"104":82})])

      fixture.set(dp102: "cold")
      write(pump, Thermostat::ATTR_OCCUPIED_HEATING_SETPOINT, 2900_i16).should eq(Status.invalid_in_state)
      pump.system_mode.cool?.should be_true
      fixture.writes.size.should eq(1)
    end
  end

  it "puts the attributes back when the heat pump rejects a command" do
    with_pump do |fixture, pump, info|
      pump.refresh
      fixture.reject_commands = true
      write_mode(pump, :off).should eq(Status.failure)
      pump.system_mode.heat?.should be_true
      info.reachable?.should be_false
      write(pump, Thermostat::ATTR_OCCUPIED_HEATING_SETPOINT, 2800_i16).should eq(Status.failure)
      pump.occupied_heating_setpoint.should eq(3000)

      pump.refresh
      info.reachable?.should be_true
    end
  end

  it "logs faults once" do
    with_pump do |fixture, pump|
      fixture.set(dp107: 4)
      Log.capture("tuya_matter") do |logs|
        2.times { pump.refresh }
        logs.check(:warn, /pool heat pump "Pool" at .* reports E3/)
        logs.empty
      end
    end
  end

  it "keeps its endpoint across restarts, and replaces it when the kind of device changes" do
    storage = Matter::Storage::Memory.new
    first = bridge_for({pool_heat_pump: [entry]}, storage)
    first.record_structure
    first.shutdown!

    second = bridge_for({pool_heat_pump: [entry]}, storage)
    second.endpoint_ids.should eq([1_u16, 2_u16])
    second.record_structure.should be_false
    second.node.endpoint!(2_u16).get_cluster!(TuyaMatter::PoolHeatPump).max_heat_setpoint_limit.should eq(4000)
    second.shutdown!

    third = bridge_for({power_switch: [entry]}, storage)
    endpoint = third.node.endpoint!(third.endpoint_ids.max)
    endpoint.get_cluster(TuyaMatter::PowerSwitch).should_not be_nil
    third.endpoint_ids.size.should eq(2)
    third.record_structure.should be_true
  ensure
    first.try &.shutdown!
    second.try &.shutdown!
    third.try &.shutdown!
  end

  it "validates its config alongside the switches" do
    pump = entry
    expect_raises(ArgumentError, "pool_heat_pump[0].key must be 16 bytes") do
      TuyaMatter::Config.parse({pool_heat_pump: [pump.merge({key: "short"})]}.to_json)
    end
    expect_raises(ArgumentError, "pool_heat_pump[0].device_id is already configured") do
      TuyaMatter::Config.parse({power_switch: [pump], pool_heat_pump: [pump]}.to_json)
    end
    expect_raises(ArgumentError, "Invalid YAML") do
      TuyaMatter::Config.parse({pool_heat_pump: [pump.merge({datapoint: 1})]}.to_json)
    end
  end
end
