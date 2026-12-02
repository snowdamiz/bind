import subprocess


def run(command, *, env=None, timeout=30):
    return subprocess.run(command, env=env, timeout=timeout, check=True,
                          text=True, stdout=subprocess.PIPE).stdout.strip()


def require_equal(label, actual, expected):
    if actual != expected:
        raise RuntimeError(f"{label}: expected {expected!r}, got {actual!r}")
