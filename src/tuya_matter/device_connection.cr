module TuyaMatter
  # The Tuya side of a bridged device: detects its protocol version, opens a
  # fresh connection for each operation and tracks whether it's reachable.
  #
  # Matter runs commands under its protocol lock, and reporting a state change
  # takes that lock too. A status poll therefore waits for the device while
  # holding only the operations lock, then reports under the protocol lock, so
  # the two are never held in the opposite order to a command.
  class DeviceConnection
    private alias Status = Matter::InteractionModel::Status
    private alias Info = Matter::Cluster::BridgedDeviceBasicInformation
    private alias ProbeFailures = Hash(String, Array(Tuya::Version))

    private PROBE_TIMEOUT = 1.5.seconds

    @client : Tuya::Client?
    @last_command_failure : String?
    @closed = false
    @operations = Mutex.new
    # Counts commands, so a poll that read the device before a command doesn't
    # report the state the command replaced
    @commands = 0_u64

    def initialize(@config : DeviceConfig, @info : Info, @device : Matter::Device, @endpoint : UInt16)
      @client = @config.version_override.try { |version| @config.client(version) }
      @info.reachable = false
      Log.info { "Configured Tuya #{self}" }
    end

    # Reads the device with *read*, detecting the protocol version first when
    # needed, and yields what it returned to be reported.
    def poll(announced_version : Tuya::Version?, read : Tuya::Client -> T, & : T ->) : Nil forall T
      commands, state = @operations.synchronize { {@commands, read_state(announced_version, read)} }
      return if state.nil?

      @device.with_protocol_lock do
        if commands == @commands
          yield state
          online
        end
      end
    end

    # Runs a command, which returns the status to answer the controller with
    def command(& : Tuya::Client -> Status) : Status
      @operations.synchronize do
        unless client = @client
          command_failed("Tuya protocol is unavailable")
          return Status.failure
        end

        status = yield client
        @commands += 1
        online
        status
      rescue error : Tuya::Error | KeyError | IO::Error
        command_failed(failure_message(error))
        Status.failure
      ensure
        close_connection(client)
      end
    end

    def close : Nil
      @operations.synchronize do
        close_connection(@client)
        @client = nil
        @closed = true
      end
    end

    def to_s(io : IO) : Nil
      io << @config.kind << ' '
      @config.label.inspect(io)
      io << " at " << Socket::IPAddress.new(@config.ip, @config.port) << " (Matter endpoint " << @endpoint << ')'
    end

    private def read_state(announced_version : Tuya::Version?, read : Tuya::Client -> T) : T? forall T
      return if @closed

      if client = @client
        read.call(client)
      else
        detect_protocol(announced_version, read)
      end
    rescue error : Tuya::Error | KeyError | IO::Error
      @client = nil if error.is_a?(Tuya::ProtocolError) && @config.version.nil?
      Log.debug { "Tuya #{self} status poll failed. #{failure_message(error)}" }
      nil
    ensure
      close_connection(client)
    end

    private def detect_protocol(announced_version : Tuya::Version?, read : Tuya::Client -> T) : T forall T
      candidates = Tuya::Version.values.reverse!
      if announced_version
        candidates.delete(announced_version)
        candidates.unshift(announced_version)
      end

      failures = ProbeFailures.new { |errors, reason| errors[reason] = [] of Tuya::Version }
      candidates.each do |version|
        state = probe(version, failures, read)
        next if state.nil?

        @client = @config.client(version)
        Log.info { "Detected Tuya #{version} for #{self}" }
        return state
      end

      details = failures.map { |reason, versions| "#{reason} (Tuya #{versions.join(", ")})" }.join(" | ")
      raise Tuya::ProtocolError.new("Status probes failed. #{details}")
    end

    private def probe(version : Tuya::Version, failures : ProbeFailures, read : Tuya::Client -> T) : T? forall T
      client = @config.client(version, timeout: PROBE_TIMEOUT)
      read.call(client)
    rescue error : Tuya::Error | KeyError | IO::Error
      failures[failure_message(error)] << version
      nil
    ensure
      close_connection(client)
    end

    private def close_connection(client : Tuya::Client?) : Nil
      client.try(&.close)
    rescue error : IO::Error
      Log.warn { "Closing Tuya #{self} failed (#{error.class})" }
    end

    private def online : Nil
      @info.reachable = true
      @last_command_failure = nil
    end

    private def command_failed(message : String) : Nil
      @info.reachable = false
      return if message == @last_command_failure

      Log.warn { "Tuya #{self} is unreachable. Command failed. #{message}" }
      @last_command_failure = message
    end

    private def failure_message(error : Exception) : String
      cause = error.is_a?(Tuya::ConnectionError) ? error.cause : error
      if (io_error = cause.as?(IO::Error)) && (os_error = io_error.os_error)
        return os_error.message
      end
      cause.try(&.message) || error.message || error.class.name
    end
  end
end
