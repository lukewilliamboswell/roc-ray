## Opt-in application records for RocRay Observatory captures.
##
## These effects are legal in `init!`, `update!`, `render!`, and tasks. They
## only add data to a capture selected by host startup policy. They do not
## reveal whether recording is enabled and cannot change application or
## drawing behavior.
##
## Every record lands in the capture's `trace` table with `scope` set to
## `app`, in one sequence with the host's own records, and carries the span of
## the `init!`, `update!`, `render!`, or task run that made it.
##
## Labels and event names are stored verbatim. Do not put input contents,
## task messages, file contents, secrets, or personal data in them. An event's
## value is stored only when the run keeps payloads (`--host-stats-payloads=full`,
## which a headless or scripted run has by default), and as its length and a
## hash with `hashed`.
##
## Zones are nested per application-code owner and must be ended in strict
## last-in, first-out order. An invalid, expired, cross-owner, double-ended, or
## out-of-order zone is a programmer error, including when recording is off.
import Host

Trace := [].{

	## Opaque identity for one active diagnostic zone.
	##
	## Only `begin!` creates a zone. Pass it unchanged to `end!`; do not retain
	## one after it has ended.
	Zone :: U64

	## Unit attached to a numeric sample. `Ratio` is a label only; its value is
	## not restricted to any particular range.
	Unit : Host.TraceUnit

	## Record one event of the app's own: a name, and a value in the app's own
	## types.
	##
	## The value is encoded as JSON with Roc's builtin encoder, so a suite that
	## imports the same type decodes it with `Json.parse`. Record what a
	## decision was made from, such as the message `update!` is about to
	## apply, so that a model can run the same decision again:
	##
	## ```roc
	## Trace.event!("message", message)
	## next = Game.apply_message(model.game, message)
	## ```
	##
	## The name must be valid UTF-8 from 1 to 255 encoded bytes; it is the
	## record's `name`. The encoded value may be any size up to 64 KiB; a
	## longer one is recorded as its length and hash.
	## Legal in `init!`, `update!`, `render!`, and tasks.
	event! : Str, _ => {}
	event! = |name, value|
		# The one place an app's value is encoded. JSON for now: CBOR, with the
		# roc-cbor package, is the intended encoding once a Roc compiler bug
		# that affects that package is fixed. Nothing in this function's type
		# names a format, so no app changes when the encoding does.
		match Json.to_str_try(value) {
			Ok(json) => Host.trace_event!(name, json)
			Err(problem) => Host.trace_event!(name, "{\"not_encoded\":\"${Str.inspect(problem)}\"}")
		}

	## Add one instantaneous annotation to the current callback or task. The
	## label must be valid UTF-8 no longer than 255 encoded bytes.
	## Legal in `init!`, `update!`, `render!`, and tasks.
	mark! : Str => {}
	mark! = |label| Host.trace_mark!(label)

	## Begin a nested diagnostic zone. The label must be valid UTF-8 no longer
	## than 255 encoded bytes. At most 64 zones may be active for one owner.
	##
	## The zone may span startup work or task waits. End it from the same
	## callback or task owner, in strict last-in, first-out order.
	## Legal in `init!`, `update!`, `render!`, and tasks.
	begin! : Str => Zone
	begin! = |label| Zone.(Host.trace_begin!(label))

	## End the most recently begun active zone for this callback or task.
	## Legal in `init!`, `update!`, `render!`, and tasks.
	end! : Zone => {}
	end! = |Zone.(token)| Host.trace_end!(token)

	## Record one signed integer sample. Its label has the same 255-byte bound.
	## Legal in `init!`, `update!`, `render!`, and tasks.
	sample_i64! : Str, { value : I64, unit : Unit } => {}
	sample_i64! = Host.trace_sample_i64!

	## Record one finite floating-point sample. Negative finite values are valid;
	## NaN and infinities are programmer errors. Its label has the same bound.
	## Legal in `init!`, `update!`, `render!`, and tasks.
	sample_f64! : Str, { value : F64, unit : Unit } => {}
	sample_f64! = Host.trace_sample_f64!
}
