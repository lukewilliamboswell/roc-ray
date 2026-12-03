set pagination off
set debuginfod enabled off
python
import json

stats = {
	"render_calls": 0,
    "alloc_calls": 0,
    "alloc_bytes": 0,
    "alloc_sizes": {},
    "realloc_calls": 0,
    "dealloc_calls": 0,
    "unreadable_alloc_sizes": 0,
    "host_calls": {},
    "host_calls_total": 0,
    "exit_code": None,
}

class CountBreakpoint(gdb.Breakpoint):
    def __init__(self, symbol, counter, size_expression=None):
        super().__init__(symbol, internal=True)
        self.counter = counter
        self.size_expression = size_expression

    def stop(self):
        stats[self.counter] += 1
        if self.size_expression is not None:
            try:
                size = int(gdb.parse_and_eval(self.size_expression))
                stats["alloc_bytes"] += size
                stats["alloc_sizes"][str(size)] = stats["alloc_sizes"].get(str(size), 0) + 1
            except gdb.error:
                stats["unreadable_alloc_sizes"] += 1
        return False

class CountHostBreakpoint(gdb.Breakpoint):
    def __init__(self, symbol):
        super().__init__(symbol, internal=True)
        self.symbol = symbol

    def stop(self):
        stats["host_calls_total"] += 1
        stats["host_calls"][self.symbol] = stats["host_calls"].get(self.symbol, 0) + 1
        return False

def record_exit(event):
    stats["exit_code"] = getattr(event, "exit_code", None)

CountBreakpoint("roc_alloc", "alloc_calls", "@SIZE_REGISTER@")
CountBreakpoint("roc_realloc", "realloc_calls")
CountBreakpoint("roc_dealloc", "dealloc_calls")
CountBreakpoint("render_for_host", "render_calls")
for symbol in @HOST_SYMBOLS@:
    CountHostBreakpoint(symbol)
gdb.events.exited.connect(record_exit)
end
run --host-headless --host-headless-frames=@FRAMES@
python print("ROC_ALLOC_STATS " + json.dumps(stats, sort_keys=True))
