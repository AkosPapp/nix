import http.server
import json
import subprocess
import sys

SOCKET, PORT, REDIS_CLI = sys.argv[1:]
BOUNDS = (1, 2, 4, 8, 16, 33, 66, 132, 264, 528, 1056, 2113, 4227, 8454, 16908, 33816, 67633, 135266, 270532, 500000, 541065, 1073741)


def metrics(histograms):
    lines = ["# TYPE redis_command_execution_duration_seconds histogram"]
    for command, data in histograms.items():
        label = json.dumps(command)
        buckets = sorted((int(bound), count) for bound, count in data["histogram_usec"].items())
        index, count = 0, 0
        for bound in BOUNDS:
            while index < len(buckets) and buckets[index][0] <= bound:
                count = buckets[index][1]
                index += 1
            lines.append(f'redis_command_execution_duration_seconds_bucket{{cmd={label},le="{bound / 1000000:g}"}} {count}')
        lines.append(f'redis_command_execution_duration_seconds_bucket{{cmd={label},le="+Inf"}} {data["calls"]}')
        lines.append(f'redis_command_execution_duration_seconds_count{{cmd={label}}} {data["calls"]}')
    return "\n".join(lines) + "\n"


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/metrics":
            self.send_error(404)
            return
        try:
            raw = subprocess.check_output([REDIS_CLI, "-s", SOCKET, "--json", "LATENCY", "HISTOGRAM"], timeout=5)
            body = metrics(json.loads(raw)).encode()
        except (subprocess.SubprocessError, ValueError, KeyError) as error:
            self.send_error(503, str(error))
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    http.server.HTTPServer(("127.0.0.1", int(PORT)), Handler).serve_forever()
