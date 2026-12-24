"""Time a disposable two-slot Wick pool with three locally cached images."""
import argparse
import http.client
import json
import socket
import statistics
import subprocess
import time


def measure(label, iterations, action):
    times = []
    for _ in range(iterations):
        start = time.perf_counter_ns()
        action()
        times.append((time.perf_counter_ns() - start) / 1e6)
    print(f"{label}: first {times[0]:.3f} ms, median {statistics.median(times):.3f} ms"
          f" over {iterations} runs")


def run(path, df_only):
    def cli(*args):
        return subprocess.check_output(["docker", "-H", "unix://" + path, *args], timeout=30)

    def get(route):
        with socket.socket(socket.AF_UNIX) as peer:
            peer.settimeout(10)
            peer.connect(path)
            peer.sendall(f"GET {route} HTTP/1.1\r\nHost: wick\r\n\r\n".encode())
            with http.client.HTTPResponse(peer) as response:
                response.begin()
                data = response.read()
                assert response.status == 200, (response.status, data)
                return data

    if not df_only and json.loads(get("/wick/compose/v1"))["containers"]:
        raise RuntimeError("expected an idle Wick pool")
    for query, args in [("", []), ("?verbose=1", ["-v"])]:
        route = "/v1.52/system/df" + query
        measure(route, 101, lambda: get(route))
        measure(" ".join(["docker", "system", "df", *args]), 11, lambda: cli("system", "df", *args))

    if df_only:
        return

    # Evict the oldest base on every launch after the first rotation.
    samples = {name: [] for name in ("networkstatic/iperf3", "nginx:alpine", "alpine")}
    for _ in range(6):
        for name, times in samples.items():
            start = time.perf_counter_ns()
            cli("run", "--rm", "--pull", "never", "--entrypoint", "/bin/true", name)
            times.append(round((time.perf_counter_ns() - start) / 1e6, 1))
    for name, times in samples.items():
        print(f"{name}: median {statistics.median(times):.1f} ms, samples {times}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("socket")
    parser.add_argument("--df-only", action="store_true", help="skip image launches")
    args = parser.parse_args()
    run(args.socket, args.df_only)
