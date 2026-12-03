## Shared implementation of standard-output and standard-error writers.
import Host
import Resource

Stdio := [].{

	## Why one atomic write could not be queued.
	WriteError : Host.StdioWriteError

	## An authorized destination in the host's queued stdio service.
	Writer := { authority : Resource.Authority, stream : Host.StdioStream }.{

		## Queue the text and its newline atomically.
		line! : Writer, Str => Try({}, WriteError)
		line! = |writer, text| Host.stdio_write_line!(writer.authority, { stream: writer.stream, text })

		## Queue the text without a newline.
		write! : Writer, Str => Try({}, WriteError)
		write! = |writer, text| Host.stdio_write_text!(writer.authority, { stream: writer.stream, text })

		## Queue raw bytes.
		write_bytes! : Writer, List(U8) => Try({}, WriteError)
		write_bytes! = |writer, bytes| Host.stdio_write_bytes!(writer.authority, { stream: writer.stream, bytes })
	}
}
