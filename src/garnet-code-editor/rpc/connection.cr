require "json"

module Garnet::CodeEditor::RPC
  # A framed JSON message stream to a peer, usually a child process's stdio.
  #
  # A reader fiber parses incoming frames into a queue and a writer fiber
  # drains an outgoing queue, so neither `#send` nor `#drain` ever blocks the
  # caller: a UI thread calls `#drain` once per frame and handles whatever
  # has arrived. Both queues are guarded by a mutex, so the connection also
  # works when fibers run on several threads.
  #
  # The connection never raises when the peer dies: `#alive?` turns false,
  # `#error` says why, and `#exit_code` reports the child's status once it
  # has been reaped.
  #
  # ```
  # conn = RPC::Connection.spawn("crystalline", env: {"CRYSTAL_PATH" => path})
  # conn.send(%({"jsonrpc":"2.0","method":"exit"}))
  # conn.drain # => messages received so far
  # ```
  class Connection
    # Lines kept from the peer's stderr.
    STDERR_LINES = 200

    getter name : String
    getter process : Process?

    @input : IO
    @output : IO
    @inbox = Deque(JSON::Any).new
    @outbox = Deque(String).new
    @stderr_lines = Deque(String).new
    @mutex = Mutex.new
    @wake = Channel(Nil).new(1)
    @reader_done = Atomic(Bool).new(false)
    @writer_done = Atomic(Bool).new(false)
    @closing = Atomic(Bool).new(false)
    @error : String? = nil
    @exit_code : Int32? = nil
    @exited = Atomic(Bool).new(false)

    # Starts *command* with piped stdio and connects to it. *env* entries are
    # added to (and, for `nil` values, removed from) the inherited
    # environment, which is how a host passes `CRYSTAL_PATH`. Raises
    # `File::NotFoundError` or `IO::Error` when the command cannot start.
    def self.spawn(command : String, args : Enumerable(String) = [] of String, *,
                   env : Process::Env = nil, chdir : String? = nil,
                   name : String = File.basename(command)) : Connection
      process = Process.new(command, args.to_a, env: env, chdir: chdir,
        input: :pipe, output: :pipe, error: :pipe)
      new(process.output, process.input, process: process, stderr: process.error, name: name)
    end

    # Connects to a peer that writes frames to *input* and reads frames from
    # *output*. With *process*, the child is reaped in the background and
    # terminated by `#close`. With *stderr*, its lines are kept for
    # `#stderr_lines`.
    def initialize(@input : IO, @output : IO, *, @process : Process? = nil, stderr : IO? = nil,
                   @name : String = "rpc")
      ::spawn(name: "#{@name}.reader") { read_loop }
      ::spawn(name: "#{@name}.writer") { write_loop }
      if err = stderr
        ::spawn(name: "#{@name}.stderr") { stderr_loop(err) }
      end
      @exited.set(true) unless @process
    end

    # Queues *body* to be framed and written. Returns `false` (and drops the
    # message) once the connection is closing or the peer is gone.
    def send(body : String) : Bool
      return false if @closing.get || @writer_done.get || @reader_done.get
      @mutex.synchronize { @outbox << body }
      wake_writer
      true
    end

    # Removes and returns every message received since the last call.
    def drain : Array(JSON::Any)
      @mutex.synchronize do
        messages = @inbox.to_a
        @inbox.clear
        messages
      end
    end

    # Whether messages may still flow both ways.
    def alive? : Bool
      !@reader_done.get && !@writer_done.get && !@closing.get
    end

    # Whether the peer's output stream has ended (it exited or closed stdout).
    def ended? : Bool
      @reader_done.get
    end

    # Why the connection failed, if it did.
    def error : String?
      @mutex.synchronize { @error }
    end

    # The child's exit code, once it has exited (`nil` while running, for an
    # in-process peer, or when it was killed by a signal).
    def exit_code : Int32?
      @mutex.synchronize { @exit_code }
    end

    # Whether the child process has exited (always true without a process).
    def exited? : Bool
      @exited.get
    end

    # The most recent lines the peer wrote to stderr.
    def stderr_lines : Array(String)
      @mutex.synchronize { @stderr_lines.to_a }
    end

    # Stops accepting messages, flushes those already queued, then closes
    # the peer's input. A child that has not exited after *grace* is
    # terminated. Never blocks.
    def close(grace : Time::Span = 2.seconds) : Nil
      return if @closing.swap(true)
      wake_writer
      child = @process
      return unless child
      ::spawn(name: "#{@name}.reaper") do
        deadline = Time.instant + grace
        while !@exited.get && Time.instant < deadline
          sleep 20.milliseconds
        end
        child.terminate(graceful: false) unless @exited.get
      rescue RuntimeError
        # The child exited between the check and the signal.
      end
    end

    private def read_loop : Nil
      while body = Framing.read(@input)
        begin
          message = JSON.parse(body)
          @mutex.synchronize { @inbox << message }
        rescue ex : JSON::ParseException
          record_error("Invalid JSON from #{@name}: #{ex.message}")
        end
      end
    rescue ex : IO::Error | ProtocolError
      record_error("#{@name} stream failed: #{ex.message}") unless @closing.get
    ensure
      @reader_done.set(true)
      wake_writer
      # `Process#wait` closes the child's stdin, so reap it only once its
      # output has ended (it exited or is about to).
      if child = @process
        ::spawn(name: "#{@name}.wait") { wait_loop(child) }
      end
    end

    private def write_loop : Nil
      loop do
        body = @mutex.synchronize { @outbox.shift? }
        if body
          Framing.write(@output, body)
        elsif @closing.get || @reader_done.get
          break
        else
          @wake.receive
        end
      end
    rescue ex : IO::Error
      record_error("Writing to #{@name} failed: #{ex.message}")
    ensure
      @writer_done.set(true)
      begin
        @output.close
      rescue IO::Error
      end
    end

    private def stderr_loop(io : IO) : Nil
      while line = io.gets(chomp: true)
        @mutex.synchronize do
          @stderr_lines << line
          @stderr_lines.shift if @stderr_lines.size > STDERR_LINES
        end
      end
    rescue IO::Error
    end

    private def wait_loop(child : Process) : Nil
      status = child.wait
      @mutex.synchronize { @exit_code = status.normal_exit? ? status.exit_code : nil }
    rescue ex : RuntimeError | IO::Error
      record_error("Waiting for #{@name} failed: #{ex.message}")
    ensure
      @exited.set(true)
    end

    private def record_error(message : String) : Nil
      @mutex.synchronize { @error ||= message }
    end

    private def wake_writer : Nil
      select
      when @wake.send(nil)
      else
      end
    end
  end
end
