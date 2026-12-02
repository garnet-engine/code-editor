require "json"

module Garnet::CodeEditor::RPC
  # Raised when a peer sends bytes that do not form a valid message frame.
  class ProtocolError < Exception
  end

  # `Content-Length` message framing shared by the Language Server Protocol
  # and the Debug Adapter Protocol: a block of `Name: value` header lines,
  # a blank line, then exactly `Content-Length` bytes of UTF-8 JSON.
  #
  # ```
  # io = IO::Memory.new
  # RPC::Framing.write(io, %({"jsonrpc":"2.0"}))
  # io.rewind
  # RPC::Framing.read(io) # => %({"jsonrpc":"2.0"})
  # ```
  module Framing
    # Largest body accepted from a peer, guarding against a corrupt header
    # asking for an absurd allocation.
    MAX_BODY = 256 * 1024 * 1024

    # Reads one framed body from *io*. Returns `nil` at a clean end of
    # stream (before any header byte). Raises `ProtocolError` for a missing
    # or invalid `Content-Length`, and `IO::EOFError` when the stream ends
    # inside a frame.
    def self.read(io : IO) : String?
      length = read_headers(io)
      return unless length
      body = Bytes.new(length)
      io.read_fully(body)
      String.new(body)
    end

    # Encodes *body* as a complete frame.
    def self.encode(body : String) : String
      "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
    end

    # Writes *body* as one frame to *io* and flushes it.
    def self.write(io : IO, body : String) : Nil
      io << "Content-Length: " << body.bytesize << "\r\n\r\n" << body
      io.flush
    end

    private def self.read_headers(io : IO) : Int32?
      length = nil
      seen_header = false
      while line = io.gets(chomp: true)
        if line.empty?
          # Tolerate stray blank lines between frames.
          next unless seen_header
          raise ProtocolError.new("Frame header has no Content-Length") unless length
          return length
        end
        seen_header = true
        name, _, value = line.partition(':')
        next unless name.strip.compare("Content-Length", case_insensitive: true) == 0
        parsed = value.strip.to_i?
        raise ProtocolError.new("Invalid Content-Length #{value.strip.inspect}") unless parsed && 0 <= parsed <= MAX_BODY
        length = parsed
      end
      raise IO::EOFError.new("Stream ended inside a frame header") if seen_header
      nil
    end
  end

  # Reads *key* from *any* when it is a JSON object, else `nil`. Peers can
  # send `null` or the wrong shape anywhere; parsing never raises on that.
  def self.get(any : JSON::Any?, key : String) : JSON::Any?
    any.try(&.as_h?).try(&.[key]?)
  end
end
