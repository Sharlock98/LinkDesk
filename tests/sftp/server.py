"""Run the Swift test against a disposable, loopback-only SFTP server."""
import asyncio
import pathlib
import subprocess
import sys
import tempfile

import asyncssh


class FileServer(asyncssh.SFTPServer):
    def read(self, file_obj, offset, size):
        if "retry-range" in str(file_obj.name) and 19*1024*1024 <= offset < 22*1024*1024:
            marker = self.scratch / "range-failed"
            if not marker.exists():
                marker.touch()
                raise asyncssh.SFTPFailure("Simulated interruption")
        if "short-read" in str(file_obj.name):
            size = min(size, 8191)
        return super().read(file_obj, offset, size)


class Server(asyncssh.SSHServer):
    def connection_made(self, conn):
        if (self.scratch / "one-session").exists():
            conn.abort()

    def public_key_auth_supported(self):
        return True

    def validate_public_key(self, username, key):
        return username == 'sample' and key == self.test_key

    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        return username == 'sample' and password == 'test-only'


async def delayed_connection(reader, writer, port, delay):
    # Schedule all packets independently to simulate propagation delay, not a bandwidth limit.
    upstream, downstream = await asyncio.open_connection("127.0.0.1", port)
    loop = asyncio.get_running_loop()

    async def forward(source, destination):
        try:
            while data := await source.read(65536):
                loop.call_later(delay, destination.write, data)
        finally:
            loop.call_later(delay, destination.close)

    await asyncio.gather(forward(reader, downstream), forward(upstream, writer))


async def main():
    key = asyncssh.generate_private_key('ssh-ed25519')
    identity = asyncssh.generate_private_key('ssh-ed25519')
    Server.test_key = identity.convert_to_public()
    subprocess.run(['ssh-add', '-'], input=identity.export_private_key(), check=True)
    with tempfile.TemporaryDirectory() as tmp:
        FileServer.scratch = Server.scratch = pathlib.Path(tmp)
        root = pathlib.Path(tmp) / 'remote'
        root.mkdir()
        (root / '子目录').mkdir()
        async with await asyncssh.create_server(
            Server, '127.0.0.1', 0, server_host_keys=[key],
            sftp_factory=lambda chan: FileServer(chan, chroot=str(root))
        ) as server:
            async def run(port):
                process = await asyncio.create_subprocess_exec(
                    sys.argv[1], str(port), key.get_fingerprint(), tmp)
                return await asyncio.wait_for(process.wait(), 90)

            if len(sys.argv) == 2:
                return await run(server.get_port())
            delay = float(sys.argv[2]) / 2000

            async def relay(reader, writer):
                await delayed_connection(reader, writer, server.get_port(), delay)

            async with await asyncio.start_server(relay, '127.0.0.1', 0) as proxy:
                return await run(proxy.sockets[0].getsockname()[1])


sys.exit(asyncio.run(main()))
