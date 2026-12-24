"""A loopback-only RustDesk test peer using the repository's protobuf schema."""

import hashlib
import socket
import threading
import time
import uuid

import message_pb2 as pb


class Peer:
    def __init__(self, password=None, file_transfer=False):
        self.socket = socket.create_connection(("127.0.0.1", 21118), timeout=15)
        self.accepted = threading.Event()
        self.closed = threading.Event()
        self.frames = 0
        self.fixture_received = threading.Event()
        self.errors = []
        self.lock = threading.Lock()
        challenge = self.receive()
        if challenge.WhichOneof("union") != "hash":
            raise RuntimeError("Direct server did not send a login challenge")
        login = pb.LoginRequest(
            username="127.0.0.1", my_id="ci-peer", my_name="CI test peer",
            version="1.5.5", my_platform="Linux", session_id=time.time_ns(),
            hwid=uuid.uuid4().bytes,
        )
        if password:
            first = hashlib.sha256((password + challenge.hash.salt).encode()).digest()
            login.password = hashlib.sha256(first + challenge.hash.challenge.encode()).digest()
        login.option.disable_audio = pb.OptionMessage.Yes
        login.option.supported_decoding.ability_vp9 = 1
        login.option.supported_decoding.ability_vp8 = 1
        login.option.custom_fps = 5
        if file_transfer:
            login.file_transfer.SetInParent()
        self.send(pb.Message(login_request=login))
        self.socket.settimeout(None)
        self.thread = threading.Thread(target=self.read_loop, daemon=True)
        self.thread.start()

    def read_exact(self, size):
        result = bytearray()
        while len(result) < size:
            part = self.socket.recv(size - len(result))
            if not part:
                raise EOFError("Peer disconnected")
            result.extend(part)
        return result

    def receive(self):
        first = self.read_exact(1)
        length = (first[0] & 3) + 1
        header = first + self.read_exact(length - 1)
        size = int.from_bytes(header, "little") >> 2
        if size > 32 * 1024 * 1024:
            raise RuntimeError("Unexpectedly large test frame")
        return pb.Message.FromString(self.read_exact(size))

    def send(self, message):
        body = message.SerializeToString()
        size = len(body)
        length = next(n for n in range(1, 5) if size < (1 << (8 * n - 2)))
        header = ((size << 2) | (length - 1)).to_bytes(length, "little")
        with self.lock:
            self.socket.sendall(header + body)

    def read_loop(self):
        try:
            while True:
                message = self.receive()
                kind = message.WhichOneof("union")
                if kind == "login_response":
                    response = message.login_response
                    if response.WhichOneof("union") == "peer_info":
                        self.accepted.set()
                    else:
                        self.errors.append(response.error)
                elif kind == "test_delay":
                    if not message.test_delay.from_client:
                        self.send(message)
                elif kind == "video_frame":
                    self.frames += 1
                    self.send(pb.Message(misc=pb.Misc(video_received=True)))
                elif kind == "file_response":
                    reply = message.file_response
                    if reply.HasField("digest") and reply.digest.id == 27:
                        confirm = pb.FileTransferSendConfirmRequest(id=27, file_num=0, offset_blk=0)
                        self.send(pb.Message(file_action=pb.FileAction(send_confirm=confirm)))
                    elif reply.HasField("block") and reply.block.id == 27 and reply.block.data == b"Panel test\n":
                        self.fixture_received.set()
        except (OSError, EOFError):
            self.closed.set()

    def chat(self):
        self.send(pb.Message(misc=pb.Misc(chat_message=pb.ChatMessage(text="CI banner chat"))))

    def request_fixture(self, path):
        request = pb.FileTransferSendRequest(id=27, path=str(path))
        self.send(pb.Message(file_action=pb.FileAction(send=request)))
        return self.fixture_received.wait(5)

    def close(self):
        try:
            self.socket.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.socket.close()
        self.thread.join(timeout=2)
