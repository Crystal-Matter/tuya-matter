# A pool heat pump on Tuya 3.3 that keeps a setpoint and limits for each mode
class HeatPumpFixture
  KEY = "0123456789abcdef"

  getter datapoints : Hash(String, JSON::Any)
  getter writes = [] of String
  property? reject_commands : Bool = false

  @server = TCPServer.new("127.0.0.1", 0)
  @done = Channel(Nil).new

  def initialize
    @datapoints = JSON.parse(<<-JSON).as_h
      {"101":true,"102":"heating","104":30,"105":"perfect","106":"c","107":0,"109":80,"110":40,"111":18,
      "114":255,"115":18,"116":0,"117":240,"123":true,"125":1704}
      JSON
    spawn do
      while socket = @server.accept?
        begin
          serve(socket)
        rescue IO::Error | Tuya::ProtocolError
          # The client disconnected or tried a different protocol.
        ensure
          socket.close
        end
      end
    ensure
      @done.close
    end
  end

  def port : Int32
    @server.local_address.port
  end

  def set(**values) : Nil
    values.each { |id, value| @datapoints[id.to_s.lchop("dp")] = JSON.parse(value.to_json) }
  end

  def close : Nil
    @server.close
    @done.receive?
  end

  private def serve(socket : TCPSocket) : Nil
    key = KEY.to_slice
    socket.read_timeout = 1.second
    loop do
      request = Tuya::Frame.read(socket, Tuya::FrameFormat::CRC, key)
      code = 0_u32
      payload = Bytes.empty
      case request.command
      when 10
        # Tuya 3.1 queries in plain text, which this heat pump doesn't speak
        return if request.payload[0]? == '{'.ord
        payload = Tuya::Crypto.ecb({dps: @datapoints}.to_json.to_slice, key, encrypt: true)
      when 7
        if @reject_commands
          code = 1_u32
        else
          body = String.new(Tuya::Crypto.ecb(request.payload[15..], key, encrypt: false))
          apply(JSON.parse(body)["dps"])
        end
      else
        return
      end
      reply = IO::Memory.new
      reply.write_bytes(code, IO::ByteFormat::BigEndian)
      reply.write(payload)
      frame = Tuya::Frame.new(request.sequence, request.command, reply.to_slice)
      socket.write(frame.encode(Tuya::FrameFormat::CRC, key))
    end
  end

  private def apply(values : JSON::Any) : Nil
    @writes << values.to_json
    @datapoints.merge!(values.as_h)
    case values["102"]?.try(&.as_s)
    when "cold"    then set(dp104: 26, dp110: 30, dp111: 12)
    when "heating" then set(dp104: 30, dp110: 40, dp111: 18)
    end
  end
end
