# Drives the sandbox HTTP API with the published Daytona SDK, as a person's program does (ADR-0304). SandboxSDKTests
# starts it with the two variables of a server on loopback, in an empty folder.
import os
import sys
from urllib.parse import urlsplit

url = os.environ["DAYTONA_V2_API_URL"]
if urlsplit(url).hostname != "127.0.0.1":
    sys.exit(f"{url} is not on loopback")


# The SDK goes to its makers' servers when it loses the address, with the token.
def stay_on_loopback(event, arguments):
    if event == "socket.connect":
        address = arguments[1]
        if not isinstance(address, tuple) or address[0] != "127.0.0.1":
            raise RuntimeError(f"a connection to {address}")
    elif event in ("socket.getaddrinfo", "socket.gethostbyname"):
        if arguments[0] not in ("127.0.0.1", b"127.0.0.1"):
            raise RuntimeError(f"a lookup of {arguments[0]}")


sys.addaudithook(stay_on_loopback)

from daytona import Daytona  # noqa: E402
from daytona.v2 import BadRequestError, FileNotFoundError, NotFoundError, UnsupportedOperationError  # noqa: E402


def refused(kind, call):
    try:
        call()
    except kind as error:
        return str(error)
    raise AssertionError(f"no {kind.__name__}")


client = Daytona().v2
sandbox = client.create("python:3.12-slim", name="check", env={"TOKEN": "s3"}, labels={"team": "web"})
print("created", sandbox.id)

result = sandbox.exec("run")
assert (result.exit_code, result.stdout, result.stderr) == (3, "out\n", "no\n"), result
assert sandbox.exec(argv=["printenv", "ONE"], env={"ONE": "1"}).stdout == "1\n"
assert sandbox.exec("echo $TOKEN").stdout == "s3\n"
print("ran")

handle = sandbox.process.start("run")
assert handle.wait().exit_code == 3
frames = handle.logs().items
assert "".join(frame.data for frame in frames if frame.channel == "stdout") == "out\n", frames
assert "".join(frame.data for frame in frames if frame.channel == "stderr") == "no\n", frames
print("waited")

endless = sandbox.process.start(argv=["sleep", "600"])
endless.kill()
assert endless.wait(timeout=20).reason == "signaled"
print("killed")

# More than one chunk of the guest's.
data = bytes(range(256)) * 5000
sandbox.fs.mkdir("/work")
sandbox.fs.write_bytes("/work/data", data)
assert sandbox.fs.read_bytes("/work/data") == data
sandbox.fs.write_text("/work/note", "one", atomic=True)
assert sandbox.fs.read_text("/work/note") == "one"
written = sandbox.fs.write_many({"/work/a": b"a", "/work/b": b"b"})
assert not written.errors, written
names = sorted(item.name for item in sandbox.fs.list("/work").items)
assert names == ["a", "b", "data", "note"], names
assert sandbox.fs.stat("/work/data").size == len(data)
sandbox.fs.remove("/work/a")
refused(FileNotFoundError, lambda: sandbox.fs.read_bytes("/work/a"))
print("copied")

assert [item.id for item in client.list().items] == [sandbox.id]
found = client.get(sandbox.id)
# The SDK adds the name to the labels, and searches there.
assert (found.name, found.labels) == ("check", {"team": "web", "name": "check"}), (found.name, found.labels)
assert [item.id for item in client.find_by_name("check")] == [sandbox.id]

assert "spot" in refused(BadRequestError, lambda: client.create("python:3.12-slim", spot=True))
refused(UnsupportedOperationError, lambda: sandbox.process.start("cat", stdin="open"))
print("refused")

sandbox.delete()
assert not client.list().items
refused(NotFoundError, lambda: client.get(sandbox.id))
print("deleted")
