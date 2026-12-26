# frozen_string_literal: true

module Bolt
  module Transport
    class Choria
      # Prints the output of the jobs of one poll to the console for the
      # stream option. Every reply contains the whole output of a job so far,
      # so the streamer keeps the text that it has printed of each stream, and
      # the unfinished last line that it has not printed.
      class OutputStreamer
        def initialize
          Bolt::Logger.configure_stream
          @printed = Hash.new('')
          @unfinished = {}
        end

        # Prints what a job has added to its output since the last call. A poll
        # cuts the output at any point, so an unfinished last line waits until
        # it is complete, the job has ended, or print_unfinished prints it.
        #
        # @param target [Bolt::Target] The target the job runs on
        # @param stdout [String] The stdout of the job so far
        # @param stderr [String] The stderr of the job so far
        # @param ended [Boolean] Whether the job has ended, so nothing is left to wait for
        def print(target, stdout, stderr, ended:)
          { 'out' => stdout, 'err' => stderr }.each do |stream_name, text|
            stream = [target, stream_name]
            # A redirect to /dev/stdout or /dev/stderr in the job empties the
            # file that its output goes to, so output of any length can replace
            # the printed output.
            @printed[stream] = '' unless text.start_with?(@printed[stream])
            added = text.byteslice(@printed[stream].bytesize..)
            complete = ended ? added : added.rpartition("\n").first(2).join
            @unfinished[stream] = added.byteslice(complete.bytesize..)
            # The text of a job that has ended has to stay too. Otherwise, a
            # bolt_tasks round that is repeated because 1 of its requests
            # failed would print the output of the job again.
            @printed[stream] = ended ? text : @printed[stream] + complete
            Bolt::Logger.log_stream(complete, stream_name, target)
          end
        end

        # Prints the unfinished last line of each stream of a job that gets no
        # further round, since the job timed out or its target failed in the
        # poll. A job that has ended has no unfinished line.
        #
        # @param target [Bolt::Target] The target the job runs on
        def print_unfinished(target)
          %w[out err].each do |stream_name|
            Bolt::Logger.log_stream(@unfinished.delete([target, stream_name]).to_s, stream_name, target)
          end
        end
      end
    end
  end
end
