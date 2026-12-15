"""Minimal RustDesk file-transfer controller over direct IP access (plaintext, no key exchange).

Logs in with the permanent password as a file-transfer session, asks the host to send one file
and reads the socket at --rate bytes per second (0: as fast as it can) for --secs seconds, then
closes. Prints one JSON line per 10 s and a summary. The password comes from RD_PW.
"""
import argparse
import hashlib
import json
import os
import socket
import time

import message_pb2 as pb


def frame(data):
    n = len(data)
    if n <= 0x3F:
        head = (n << 2).to_bytes(1, "little")
    elif n <= 0x3FFF:
        head = ((n << 2) | 1).to_bytes(2, "little")
    elif n <= 0x3FFFFF:
        head = ((n << 2) | 2).to_bytes(3, "little")
    else:
        head = ((n << 2) | 3).to_bytes(4, "little")
    return head + data


class Conn:
    def __init__(self, port, rate):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=10)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 256 * 1024)
        self.buf = bytearray()
        self.rate = rate
        self.read = 0
        self.t0 = time.time()

    def _need(self, n, deadline):
        while len(self.buf) < n:
            left = deadline - time.time()
            if left <= 0:
                raise TimeoutError
            self.sock.settimeout(left)
            chunk = self.sock.recv(16384 if self.rate else 1 << 20)
            if not chunk:
                raise EOFError("peer closed the connection")
            self.buf += chunk
            self.read += len(chunk)
            if self.rate:
                ahead = self.t0 + self.read / self.rate - time.time()
                if ahead > 0:
                    time.sleep(ahead)

    def recv(self, timeout):
        deadline = time.time() + timeout
        self._need(1, deadline)
        head_len = (self.buf[0] & 3) + 1
        self._need(head_len, deadline)
        n = int.from_bytes(self.buf[:head_len], "little") >> 2
        self._need(head_len + n, deadline)
        data = bytes(self.buf[head_len:head_len + n])
        del self.buf[:head_len + n]
        msg = pb.Message()
        msg.ParseFromString(data)
        return msg

    def send(self, msg):
        self.sock.sendall(frame(msg.SerializeToString()))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=21118)
    ap.add_argument("--path", required=True)
    ap.add_argument("--rate", type=int, default=0)
    ap.add_argument("--secs", type=float, default=240)
    args = ap.parse_args()
    out = {"rate": args.rate, "events": []}
    t0 = time.time()

    def note(kind, value=""):
        out["events"].append({"t": round(time.time() - t0, 2), kind: value})

    conn = Conn(args.port, args.rate)
    while True:
        msg = conn.recv(15)
        kind = msg.WhichOneof("union")
        if kind == "hash":
            break
        note("pre_login", kind)
    pw = os.environ["RD_PW"].encode()
    first = hashlib.sha256(pw + msg.hash.salt.encode()).digest()
    login = pb.Message()
    lr = login.login_request
    lr.username = "127.0.0.1"
    lr.password = hashlib.sha256(first + msg.hash.challenge.encode()).digest()
    lr.my_id = "e2eprobe"
    lr.my_name = "e2eprobe"
    lr.version = "1.5.5"
    lr.my_platform = "Windows"
    lr.file_transfer.dir = ""
    lr.file_transfer.show_hidden = False
    conn.send(login)

    deadline = time.time() + 30
    while True:
        msg = conn.recv(max(1, deadline - time.time()))
        kind = msg.WhichOneof("union")
        if kind == "login_response":
            if msg.login_response.WhichOneof("union") == "error":
                out["login"] = "error: " + msg.login_response.error
                print(json.dumps(out), flush=True)
                return
            out["login"] = "ok"
            break
        if kind == "test_delay":
            conn.send(msg)
        else:
            note("pre_login_response", kind)

    req = pb.Message()
    s = req.file_action.send
    s.id = 7
    s.path = args.path
    s.include_hidden = False
    s.file_num = 0
    conn.send(req)
    note("sent", "send request")

    blocks = data = 0
    last_print = time.time()
    end = time.time() + args.secs
    while time.time() < end:
        try:
            msg = conn.recv(end - time.time())
        except TimeoutError:
            break
        except EOFError as e:
            note("closed", str(e))
            break
        kind = msg.WhichOneof("union")
        if kind == "test_delay":
            conn.send(msg)
        elif kind == "file_response":
            fk = msg.file_response.WhichOneof("union")
            fr = getattr(msg.file_response, fk)
            if fk == "block":
                blocks += 1
                data += len(fr.data)
            elif fk == "digest":
                note("digest", {"file_num": fr.file_num, "size": fr.file_size})
                c = pb.Message()
                c.file_action.send_confirm.id = fr.id
                c.file_action.send_confirm.file_num = fr.file_num
                c.file_action.send_confirm.offset_blk = 0
                conn.send(c)
            elif fk == "dir":
                note("dir", {"entries": len(fr.entries)})
            else:
                note(fk, str(fr)[:200])
                if fk in ("done", "error"):
                    break
        if time.time() - last_print >= 10:
            last_print = time.time()
            print(json.dumps({"t": round(time.time() - t0, 1), "socket_bytes": conn.read,
                              "blocks": blocks, "block_bytes": data}), flush=True)
    out.update({"secs": round(time.time() - t0, 1), "socket_bytes": conn.read, "blocks": blocks,
                "block_bytes": data})
    conn.sock.close()
    print(json.dumps(out), flush=True)


if __name__ == "__main__":
    main()
