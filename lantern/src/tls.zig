//! The server side of TLS 1.3, for the node's https page: a browser gives a
//! page the microphone only over https. A copy of keygate's tests' server
//! (keygate/src/tls_server.zig), with a certificate that is kept.
//!
//! It does the least that today's browsers need: one cipher suite
//! (TLS_CHACHA20_POLY1305_SHA256), two key exchanges and a self-signed
//! ECDSA P-256 certificate.
//!
//! The key exchange is X25519MLKEM768 (RFC 10024) with every phone that
//! offers it, X25519 alone with the others. What goes over the air can be
//! recorded today and kept until a quantum computer breaks X25519; ML-KEM is
//! made to withstand that, and the two together are no weaker than X25519.
//!
//! All this is against who listens. The certificate is self-signed and no
//! phone can check it: who gets in between, on the same Wi-Fi, can show one
//! of their own today, with no such computer.
//!
//! No TLS 1.2, no session tickets, no client certificates, no key update.
//! A hello has to be in one record and to bring a share this server takes
//! (it never asks for another one), and a connection that is refused is
//! closed without an alert that says why. It has not been looked at by
//! anyone but us: good for a try on one's own network, and to be replaced or
//! reviewed before anyone relies on it.

const std = @import("std");
const Io = std.Io;
const crypto = std.crypto;
const tls = crypto.tls;
const sock = @import("sock.zig"); // (the tests)
const Sha256 = crypto.hash.sha2.Sha256;
const Hkdf = crypto.kdf.hkdf.HkdfSha256;
const Hmac = crypto.auth.hmac.sha2.HmacSha256;
const Aead = crypto.aead.chacha_poly.ChaCha20Poly1305;
const X25519 = crypto.dh.X25519;
const MlKem = crypto.kem.ml_kem.MLKem768;
const Ecdsa = crypto.sign.ecdsa.EcdsaP256Sha256;

// Record content types and handshake message types (RFC 8446).
const ct_change_cipher_spec = 20;
const ct_handshake = 22;
const ct_application_data = 23;
const hs_client_hello = 1;
const hs_server_hello = 2;
const hs_encrypted_extensions = 8;
const hs_certificate = 11;
const hs_certificate_verify = 15;
const hs_finished = 20;

const suite_chacha20_poly1305_sha256 = 0x1303;
/// What the phone's connection got its keys from.
pub const Group = enum(u16) {
    X25519 = 0x001d,
    X25519MLKEM768 = 0x11ec,
};
/// ML-KEM's part comes first in both shares and in the secret, then X25519's.
const hybrid_client_len = MlKem.PublicKey.encoded_length + X25519.public_length;
const hybrid_server_len = MlKem.ciphertext_length + X25519.public_length;
const ext_supported_versions = 43;
const ext_key_share = 51;
const scheme_ecdsa_secp256r1_sha256 = 0x0403;

/// Most text put into one record: half of what TLS allows.
const max_plain = 8 * 1024;
/// What a record may hold, its kind and padding included (RFC 8446, 5.4).
const max_inner = (1 << 14) + 1;

pub const Error = error{
    /// The client's hello cannot be answered by this server: no TLS 1.3,
    /// no ChaCha20-Poly1305, or no share of one of the two groups in it.
    TlsHandshakeFailure,
    /// A key share that is none, or that is there twice.
    TlsIllegalParameter,
    TlsUnexpectedMessage,
    TlsDecodeError,
    TlsBadRecordMac,
    TlsRecordOverflow,
    /// The client's Finished message is not the one the handshake gives.
    TlsDecryptError,
    IdentityElement,
    NonCanonical,
    ReadFailed,
    WriteFailed,
    EndOfStream,
};

/// The key and the certificate the node shows: self-signed, for the name
/// "lantern.home", valid from 2025 to the end of 2049 (a Pi without a clock
/// may think it is any day).
pub const Identity = struct {
    key: Ecdsa.KeyPair,
    cert_buf: [512]u8 = undefined,
    cert_len: usize = 0,

    pub fn generate(io: Io) !Identity {
        var id: Identity = .{ .key = Ecdsa.KeyPair.generate(io) };
        var serial: [8]u8 = undefined;
        io.random(&serial);
        // positive, and no leading zero byte
        serial[0] = (serial[0] & 0x3f) | 0x40;
        var scratch: [4096]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        const made = try certificate(fba.allocator(), id.key, &serial);
        if (made.len > id.cert_buf.len) return error.OutOfMemory;
        @memcpy(id.cert_buf[0..made.len], made);
        id.cert_len = made.len;
        return id;
    }

    /// As kept in a file: the secret key, then the certificate. The same
    /// certificate at each start is one warning for a phone, not one a day.
    pub fn save(id: *const Identity, buf: *[32 + 512]u8) []const u8 {
        buf[0..32].* = id.key.secret_key.toBytes();
        @memcpy(buf[32..][0..id.cert_len], id.cert());
        return buf[0 .. 32 + id.cert_len];
    }

    pub fn load(bytes: []const u8) !Identity {
        if (bytes.len < 32 + 64 or bytes.len > 32 + 512) return error.BadIdentity;
        var id: Identity = .{ .key = try Ecdsa.KeyPair.fromSecretKey(try Ecdsa.SecretKey.fromBytes(bytes[0..32].*)) };
        const der_cert = bytes[32..];
        // whole (its first bytes say how long it is), and of this key
        const len = 4 + @as(usize, std.mem.readInt(u16, der_cert[2..4], .big));
        if (der_cert[0] != 0x30 or der_cert[1] != 0x82 or len != der_cert.len) return error.BadIdentity;
        if (std.mem.indexOf(u8, der_cert, &id.key.public_key.toUncompressedSec1()) == null) return error.BadIdentity;
        id.cert_len = der_cert.len;
        @memcpy(id.cert_buf[0..id.cert_len], der_cert);
        return id;
    }

    /// The certificate, DER.
    pub fn cert(id: *const Identity) []const u8 {
        return id.cert_buf[0..id.cert_len];
    }
};

const oid_ecdsa_with_sha256 = [_]u8{ 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02 };
const oid_ec_public_key = [_]u8{ 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 };
const oid_prime256v1 = [_]u8{ 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 };
const oid_common_name = [_]u8{ 0x06, 0x03, 0x55, 0x04, 0x03 };
const oid_subject_alt_name = [_]u8{ 0x06, 0x03, 0x55, 0x1d, 0x11 };

/// One DER element: the tag, the length, and `parts` one after another.
fn der(a: std.mem.Allocator, tag: u8, parts: []const []const u8) ![]u8 {
    var len: usize = 0;
    for (parts) |p| len += p.len;
    var head: [4]u8 = .{ tag, 0, 0, 0 };
    var head_len: usize = 2;
    if (len < 0x80) {
        head[1] = @intCast(len);
    } else if (len < 0x100) {
        head[1] = 0x81;
        head[2] = @intCast(len);
        head_len = 3;
    } else {
        head[1] = 0x82;
        std.mem.writeInt(u16, head[2..4], @intCast(len), .big);
        head_len = 4;
    }
    const out = try a.alloc(u8, head_len + len);
    @memcpy(out[0..head_len], head[0..head_len]);
    var at = head_len;
    for (parts) |p| {
        @memcpy(out[at..][0..p.len], p);
        at += p.len;
    }
    return out;
}

/// An X.509 v3 certificate for `key`, signed with it.
fn certificate(a: std.mem.Allocator, key: Ecdsa.KeyPair, serial: []const u8) ![]u8 {
    const version = try der(a, 0xa0, &.{&[_]u8{ 0x02, 0x01, 0x02 }});
    const serial_number = try der(a, 0x02, &.{serial});
    const algorithm = try der(a, 0x30, &.{&oid_ecdsa_with_sha256});
    const common_name = try der(a, 0x30, &.{ &oid_common_name, try der(a, 0x0c, &.{"Lantern"}) });
    const name = try der(a, 0x30, &.{try der(a, 0x31, &.{common_name})});
    const validity = try der(a, 0x30, &.{
        try der(a, 0x17, &.{"250101000000Z"}),
        try der(a, 0x17, &.{"491231235959Z"}),
    });
    const point = key.public_key.toUncompressedSec1();
    const public_key = try der(a, 0x30, &.{
        try der(a, 0x30, &.{ &oid_ec_public_key, &oid_prime256v1 }),
        try der(a, 0x03, &.{ &[_]u8{0}, &point }),
    });
    const names = try der(a, 0x30, &.{try der(a, 0x82, &.{"lantern.home"})});
    const alt_name = try der(a, 0x30, &.{ &oid_subject_alt_name, try der(a, 0x04, &.{names}) });
    const extensions = try der(a, 0xa3, &.{try der(a, 0x30, &.{alt_name})});
    const tbs = try der(a, 0x30, &.{ version, serial_number, algorithm, name, validity, name, public_key, extensions });

    const signature = try key.sign(tbs, null);
    var sig_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const sig_der = signature.toDer(&sig_buf);
    return der(a, 0x30, &.{ tbs, algorithm, try der(a, 0x03, &.{ &[_]u8{0}, sig_der }) });
}

/// Reads big-endian fields out of a message.
const Cursor = struct {
    buf: []const u8,
    at: usize = 0,

    fn rest(c: Cursor) usize {
        return c.buf.len - c.at;
    }

    fn take(c: *Cursor, n: usize) error{TlsDecodeError}![]const u8 {
        if (c.rest() < n) return error.TlsDecodeError;
        defer c.at += n;
        return c.buf[c.at..][0..n];
    }

    fn int(c: *Cursor, comptime T: type) error{TlsDecodeError}!T {
        const bytes = try c.take(@divExact(@bitSizeOf(T), 8));
        return std.mem.readInt(T, bytes[0..@divExact(@bitSizeOf(T), 8)], .big);
    }
};

const Keys = struct {
    key: [Aead.key_length]u8,
    iv: [Aead.nonce_length]u8,
    seq: u64 = 0,

    fn from(secret: [Sha256.digest_length]u8) Keys {
        return .{
            .key = tls.hkdfExpandLabel(Hkdf, secret, "key", "", Aead.key_length),
            .iv = tls.hkdfExpandLabel(Hkdf, secret, "iv", "", Aead.nonce_length),
        };
    }

    /// The nonce of the next record; counts it.
    fn next(k: *Keys) [Aead.nonce_length]u8 {
        var nonce = k.iv;
        var seq: [8]u8 = undefined;
        std.mem.writeInt(u64, &seq, k.seq, .big);
        for (nonce[nonce.len - 8 ..], seq) |*n, s| n.* ^= s;
        k.seq += 1;
        return nonce;
    }
};

/// What the rest of the handshake is locked with, and what comes after it.
const Secrets = struct {
    client: [Sha256.digest_length]u8,
    server: [Sha256.digest_length]u8,
    master: [Sha256.digest_length]u8,

    fn forget(s: *Secrets) void {
        crypto.secureZero(u8, std.mem.asBytes(s));
    }

    /// From what the key exchange gave and the hash of the two hellos.
    fn from(shared: []const u8, hellos: [Sha256.digest_length]u8) Secrets {
        const zeroes: [Sha256.digest_length]u8 = @splat(0);
        const empty_hash = tls.emptyHash(Sha256);
        const early = Hkdf.extract(&[1]u8{0}, &zeroes);
        var handshake = Hkdf.extract(&tls.hkdfExpandLabel(Hkdf, early, "derived", &empty_hash, Sha256.digest_length), shared);
        defer crypto.secureZero(u8, &handshake);
        return .{
            .client = tls.hkdfExpandLabel(Hkdf, handshake, "c hs traffic", &hellos, Sha256.digest_length),
            .server = tls.hkdfExpandLabel(Hkdf, handshake, "s hs traffic", &hellos, Sha256.digest_length),
            .master = Hkdf.extract(&tls.hkdfExpandLabel(Hkdf, handshake, "derived", &empty_hash, Sha256.digest_length), &zeroes),
        };
    }
};

/// One accepted connection after its handshake. `reader` gives what the
/// client sent and `writer` takes what goes to it; a write goes out at once.
pub const Conn = struct {
    /// The socket. `input`'s buffer holds a whole record.
    input: *Io.Reader,
    output: *Io.Writer,
    reader: Io.Reader,
    writer: Io.Writer,
    read: Keys,
    write: Keys,
    /// The record last read, decrypted; what `reader` has not handed on yet
    /// is from `plain_start` to `plain_end`.
    plain: [tls.max_ciphertext_len]u8 = undefined,
    plain_start: usize = 0,
    plain_end: usize = 0,
    ended: bool = false,
    group: Group = .X25519,

    /// Does the handshake on a connection just accepted. `c` must not move
    /// afterwards: reader and writer point into it.
    pub fn accept(c: *Conn, io: Io, input: *Io.Reader, output: *Io.Writer, id: *const Identity, read_buf: []u8, write_buf: []u8) Error!void {
        std.debug.assert(input.buffer.len >= tls.max_ciphertext_record_len);
        c.* = .{
            .input = input,
            .output = output,
            .reader = .{ .vtable = &.{ .stream = stream }, .buffer = read_buf, .seek = 0, .end = 0 },
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = write_buf },
            .read = undefined,
            .write = undefined,
        };
        var transcript = Sha256.init(.{});

        // The client's hello: one record with one message.
        var session_id_buf: [32]u8 = undefined;
        var session_id: []const u8 = undefined;
        var client_share: ?[X25519.public_length]u8 = null;
        var hybrid_share: ?[hybrid_client_len]u8 = null;
        {
            const head = (try input.takeArray(tls.record_header_len)).*;
            if (head[0] != ct_handshake) return error.TlsUnexpectedMessage;
            const len = std.mem.readInt(u16, head[3..5], .big);
            if (len > tls.max_ciphertext_len) return error.TlsRecordOverflow;
            const message = try input.take(len);
            if (message.len < 4 or message[0] != hs_client_hello or std.mem.readInt(u24, message[1..4], .big) != message.len - 4) return error.TlsUnexpectedMessage;
            transcript.update(message);

            var hello: Cursor = .{ .buf = message[4..] };
            _ = try hello.take(2 + 32); // legacy version, random
            const id_echo = try hello.take(try hello.int(u8));
            if (id_echo.len > session_id_buf.len) return error.TlsDecodeError;
            @memcpy(session_id_buf[0..id_echo.len], id_echo);
            session_id = session_id_buf[0..id_echo.len];
            var suites: Cursor = .{ .buf = try hello.take(try hello.int(u16)) };
            var suite_offered = false;
            while (suites.rest() >= 2) {
                if (try suites.int(u16) == suite_chacha20_poly1305_sha256) suite_offered = true;
            }
            _ = try hello.take(try hello.int(u8)); // compression methods
            var extensions: Cursor = .{ .buf = try hello.take(try hello.int(u16)) };
            var tls13_offered = false;
            var shares_seen = false;
            while (extensions.rest() > 0) {
                const kind = try extensions.int(u16);
                var ext: Cursor = .{ .buf = try extensions.take(try extensions.int(u16)) };
                if (kind == ext_supported_versions) {
                    var versions: Cursor = .{ .buf = try ext.take(try ext.int(u8)) };
                    while (versions.rest() >= 2) {
                        if (try versions.int(u16) == 0x0304) tls13_offered = true;
                    }
                } else if (kind == ext_key_share) {
                    if (shares_seen) return error.TlsIllegalParameter;
                    shares_seen = true;
                    var shares: Cursor = .{ .buf = try ext.take(try ext.int(u16)) };
                    while (shares.rest() > 0) {
                        const group = try shares.int(u16);
                        const share = try shares.take(try shares.int(u16));
                        switch (group) {
                            @backingInt(Group.X25519) => {
                                if (share.len != X25519.public_length or client_share != null) return error.TlsIllegalParameter;
                                client_share = share[0..X25519.public_length].*;
                            },
                            @backingInt(Group.X25519MLKEM768) => {
                                if (share.len != hybrid_client_len or hybrid_share != null) return error.TlsIllegalParameter;
                                hybrid_share = share[0..hybrid_client_len].*;
                            },
                            else => {},
                        }
                    }
                }
            }
            if (!suite_offered or !tls13_offered or (client_share == null and hybrid_share == null)) return error.TlsHandshakeFailure;
        }

        // Our hello, in the clear, and the change_cipher_spec that TLS 1.3
        // servers send for old middleboxes (std's client waits for it).
        var key_pair = X25519.KeyPair.generate(io);
        defer crypto.secureZero(u8, &key_pair.secret_key);
        var secret_buf: [MlKem.shared_length + X25519.shared_length]u8 = undefined;
        defer crypto.secureZero(u8, &secret_buf);
        var share_buf: [hybrid_server_len]u8 = undefined;
        var shared: []const u8 = undefined;
        var server_share: []const u8 = undefined;
        if (hybrid_share) |*theirs| {
            c.group = .X25519MLKEM768;
            // (fails for a key whose numbers are out of range, as FIPS 203 asks)
            const key = MlKem.PublicKey.fromBytes(theirs[0..MlKem.PublicKey.encoded_length]) catch return error.TlsIllegalParameter;
            var made = key.encaps(io);
            defer crypto.secureZero(u8, &made.shared_secret);
            secret_buf[0..MlKem.shared_length].* = made.shared_secret;
            secret_buf[MlKem.shared_length..].* = try X25519.scalarmult(key_pair.secret_key, theirs[MlKem.PublicKey.encoded_length..].*);
            share_buf[0..MlKem.ciphertext_length].* = made.ciphertext;
            share_buf[MlKem.ciphertext_length..].* = key_pair.public_key;
            shared = &secret_buf;
            server_share = &share_buf;
        } else {
            secret_buf[0..X25519.shared_length].* = try X25519.scalarmult(key_pair.secret_key, client_share.?);
            share_buf[0..X25519.public_length].* = key_pair.public_key;
            shared = secret_buf[0..X25519.shared_length];
            server_share = share_buf[0..X25519.public_length];
        }
        var server_random: [32]u8 = undefined;
        io.random(&server_random);
        {
            var body_buf: [128 + hybrid_server_len]u8 = undefined;
            var body: Io.Writer = .fixed(&body_buf);
            try body.writeInt(u16, 0x0303, .big);
            try body.writeAll(&server_random);
            try body.writeByte(@intCast(session_id.len));
            try body.writeAll(session_id);
            try body.writeInt(u16, suite_chacha20_poly1305_sha256, .big);
            try body.writeByte(0); // no compression
            try body.writeInt(u16, @intCast(6 + 4 + 4 + server_share.len), .big);
            try body.writeInt(u16, ext_supported_versions, .big);
            try body.writeInt(u16, 2, .big);
            try body.writeInt(u16, 0x0304, .big);
            try body.writeInt(u16, ext_key_share, .big);
            try body.writeInt(u16, @intCast(4 + server_share.len), .big);
            try body.writeInt(u16, @backingInt(c.group), .big);
            try body.writeInt(u16, @intCast(server_share.len), .big);
            try body.writeAll(server_share);

            var record_buf: [body_buf.len + 16]u8 = undefined;
            var record: Io.Writer = .fixed(&record_buf);
            try record.writeByte(ct_handshake);
            try record.writeInt(u16, 0x0303, .big);
            try record.writeInt(u16, @intCast(4 + body.buffered().len), .big);
            try handshakeMessage(&record, &transcript, hs_server_hello, body.buffered());
            try output.writeAll(record.buffered());
            try output.writeAll(&.{ ct_change_cipher_spec, 0x03, 0x03, 0x00, 0x01, 0x01 });
        }

        // The keys for the rest of the handshake.
        var secrets: Secrets = .from(shared, transcript.peek());
        defer secrets.forget();
        c.read = .from(secrets.client);
        c.write = .from(secrets.server);

        // Encrypted: no extensions, the certificate, proof of its key, and
        // the check over everything said so far.
        {
            var flight_buf: [1536]u8 = undefined;
            var flight: Io.Writer = .fixed(&flight_buf);
            try handshakeMessage(&flight, &transcript, hs_encrypted_extensions, &.{ 0, 0 });

            const cert = id.cert();
            var cert_buf: [16 + @typeInfo(@FieldType(Identity, "cert_buf")).array.len]u8 = undefined;
            var cert_msg: Io.Writer = .fixed(&cert_buf);
            try cert_msg.writeByte(0); // no request context
            try cert_msg.writeInt(u24, @intCast(3 + cert.len + 2), .big);
            try cert_msg.writeInt(u24, @intCast(cert.len), .big);
            try cert_msg.writeAll(cert);
            try cert_msg.writeInt(u16, 0, .big); // no extensions
            try handshakeMessage(&flight, &transcript, hs_certificate, cert_msg.buffered());

            const pad: [64]u8 = @splat(' ');
            var signer = try id.key.signer(null);
            signer.update(&pad);
            signer.update("TLS 1.3, server CertificateVerify\x00");
            signer.update(&transcript.peek());
            const signature = try signer.finalize();
            var sig_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
            const sig_der = signature.toDer(&sig_buf);
            var verify_buf: [4 + Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
            var verify: Io.Writer = .fixed(&verify_buf);
            try verify.writeInt(u16, scheme_ecdsa_secp256r1_sha256, .big);
            try verify.writeInt(u16, @intCast(sig_der.len), .big);
            try verify.writeAll(sig_der);
            try handshakeMessage(&flight, &transcript, hs_certificate_verify, verify.buffered());

            var finished_key = tls.hkdfExpandLabel(Hkdf, secrets.server, "finished", "", Hmac.key_length);
            defer crypto.secureZero(u8, &finished_key);
            try handshakeMessage(&flight, &transcript, hs_finished, &tls.hmac(Hmac, &transcript.peek(), finished_key));

            try c.seal(ct_handshake, flight.buffered());
            try output.flush();
        }

        // The client's Finished, under its handshake key.
        const handshake_hash = transcript.peek();
        if (try c.open() != ct_handshake) return error.TlsUnexpectedMessage;
        const finished = c.plain[c.plain_start..c.plain_end];
        var client_finished_key = tls.hkdfExpandLabel(Hkdf, secrets.client, "finished", "", Hmac.key_length);
        defer crypto.secureZero(u8, &client_finished_key);
        const expected = tls.hmac(Hmac, &handshake_hash, client_finished_key);
        if (finished.len != 4 + expected.len or finished[0] != hs_finished or !crypto.timing_safe.eql([expected.len]u8, finished[4..][0..expected.len].*, expected)) return error.TlsDecryptError;
        c.plain_start = 0;
        c.plain_end = 0;

        // From here on: the keys for what the two have to say.
        secrets.client = tls.hkdfExpandLabel(Hkdf, secrets.master, "c ap traffic", &handshake_hash, Sha256.digest_length);
        secrets.server = tls.hkdfExpandLabel(Hkdf, secrets.master, "s ap traffic", &handshake_hash, Sha256.digest_length);
        c.read = .from(secrets.client);
        c.write = .from(secrets.server);
    }

    /// The connection is over: its keys open nothing that was recorded.
    pub fn forget(c: *Conn) void {
        crypto.secureZero(u8, std.mem.asBytes(&c.read));
        crypto.secureZero(u8, std.mem.asBytes(&c.write));
    }

    /// Encrypts `plain` (at most `max_plain` bytes) as one record of the
    /// kind `content_type` and hands it to the socket's writer.
    fn seal(c: *Conn, content_type: u8, plain: []const u8) Io.Writer.Error!void {
        std.debug.assert(plain.len <= max_plain);
        var inner: [max_plain + 1]u8 = undefined;
        @memcpy(inner[0..plain.len], plain);
        inner[plain.len] = content_type;
        const n = plain.len + 1;
        var head: [tls.record_header_len]u8 = .{ ct_application_data, 0x03, 0x03, 0, 0 };
        std.mem.writeInt(u16, head[3..5], @intCast(n + Aead.tag_length), .big);
        var sealed: [max_plain + 1]u8 = undefined;
        var tag: [Aead.tag_length]u8 = undefined;
        Aead.encrypt(sealed[0..n], &tag, inner[0..n], &head, c.write.next(), c.write.key);
        try c.output.writeAll(&head);
        try c.output.writeAll(sealed[0..n]);
        try c.output.writeAll(&tag);
    }

    /// Reads and decrypts the next record into `plain` and returns the kind
    /// of its content.
    fn open(c: *Conn) Error!u8 {
        while (true) {
            const head = (try c.input.takeArray(tls.record_header_len)).*;
            const len = std.mem.readInt(u16, head[3..5], .big);
            if (len > tls.max_ciphertext_len) return error.TlsRecordOverflow;
            const record = try c.input.take(len);
            // sent in the clear by clients, for old middleboxes
            if (head[0] == ct_change_cipher_spec) continue;
            if (head[0] != ct_application_data or len < Aead.tag_length + 1) return error.TlsUnexpectedMessage;
            const n = len - Aead.tag_length;
            if (n > max_inner) return error.TlsRecordOverflow;
            Aead.decrypt(c.plain[0..n], record[0..n], record[n..][0..Aead.tag_length].*, &head, c.read.next(), c.read.key) catch return error.TlsBadRecordMac;
            // after the content comes its kind, then padding of zeroes
            var end: usize = n;
            while (end > 0 and c.plain[end - 1] == 0) end -= 1;
            if (end == 0) return error.TlsDecodeError;
            c.plain_start = 0;
            c.plain_end = end - 1;
            return c.plain[end - 1];
        }
    }

    fn stream(io_r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const c: *Conn = @alignCast(@fieldParentPtr("reader", io_r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        if (dest.len == 0) return 0;
        while (c.plain_start == c.plain_end) {
            if (c.ended) return error.EndOfStream;
            const content_type = c.open() catch |e| switch (e) {
                error.EndOfStream => return error.EndOfStream,
                else => return error.ReadFailed,
            };
            if (content_type != ct_application_data) {
                // An alert: the client is closing, or gave up.
                c.ended = true;
                c.plain_end = c.plain_start;
                return error.EndOfStream;
            }
        }
        const n = @min(dest.len, c.plain_end - c.plain_start);
        @memcpy(dest[0..n], c.plain[c.plain_start..][0..n]);
        c.plain_start += n;
        w.advance(n);
        return n;
    }

    fn sendAll(c: *Conn, bytes: []const u8) Io.Writer.Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, max_plain);
            try c.seal(ct_application_data, rest[0..n]);
            rest = rest[n..];
        }
    }

    fn drain(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const c: *Conn = @alignCast(@fieldParentPtr("writer", io_w));
        try c.sendAll(io_w.buffered());
        io_w.end = 0;
        for (data[0 .. data.len - 1]) |d| try c.sendAll(d);
        for (0..splat) |_| try c.sendAll(data[data.len - 1]);
        try c.output.flush();
        return Io.Writer.countSplat(data, splat);
    }
};

/// Writes one handshake message (kind, length, body) and adds it to the
/// transcript.
fn handshakeMessage(out: *Io.Writer, transcript: *Sha256, kind: u8, body: []const u8) Io.Writer.Error!void {
    var head: [4]u8 = .{ kind, 0, 0, 0 };
    std.mem.writeInt(u24, head[1..4], @intCast(body.len), .big);
    transcript.update(&head);
    transcript.update(body);
    try out.writeAll(&head);
    try out.writeAll(body);
}

// ---- tests ----

const testing = std.testing;

test "the_certificate_is_one_the_standard_library_reads_and_finds_signed_by_its_own_key" {
    const id = try Identity.generate(testing.io);
    const cert: crypto.Certificate = .{ .buffer = id.cert(), .index = 0 };
    const parsed = try cert.parse();
    try testing.expectEqualStrings("Lantern", parsed.commonName());
    try parsed.verifyHostName("lantern.home");
    try testing.expectError(error.CertificateHostMismatch, parsed.verifyHostName("127.0.0.1"));
    try testing.expectError(error.CertificateHostMismatch, parsed.verifyHostName("example.com"));
    try testing.expectEqualSlices(u8, &id.key.public_key.toUncompressedSec1(), parsed.pubKey());
    // self-signed: its own key vouches for it, on a day inside its validity
    const day_in_2026: i64 = 1_780_000_000;
    try parsed.verify(parsed, day_in_2026);
    // kept and read back it is the same one
    var buf: [32 + 512]u8 = undefined;
    const back = try Identity.load(id.save(&buf));
    try testing.expectEqualSlices(u8, id.cert(), back.cert());
    try testing.expectEqualSlices(u8, &id.key.secret_key.toBytes(), &back.key.secret_key.toBytes());
    try testing.expectError(error.BadIdentity, Identity.load("short"));
}

/// A phone's hello with these key shares, as one record.
fn testHello(buf: []u8, shares: []const struct { u16, []const u8 }) []const u8 {
    var w: Io.Writer = .fixed(buf);
    var len: usize = 0;
    for (shares) |s| len += 4 + s[1].len;
    const extensions = 7 + 4 + 2 + len;
    const body = 2 + 32 + 1 + 4 + 2 + 2 + extensions;
    w.writeAll(&.{ ct_handshake, 3, 1 }) catch unreachable;
    w.writeInt(u16, @intCast(4 + body), .big) catch unreachable;
    w.writeByte(hs_client_hello) catch unreachable;
    w.writeInt(u24, @intCast(body), .big) catch unreachable;
    w.writeInt(u16, 0x0303, .big) catch unreachable;
    w.splatByteAll(7, 32) catch unreachable;
    w.writeAll(&.{ 0, 0, 2, 0x13, 0x03, 1, 0 }) catch unreachable;
    w.writeInt(u16, @intCast(extensions), .big) catch unreachable;
    w.writeAll(&.{ 0, ext_supported_versions, 0, 3, 2, 3, 4, 0, ext_key_share }) catch unreachable;
    w.writeInt(u16, @intCast(2 + len), .big) catch unreachable;
    w.writeInt(u16, @intCast(len), .big) catch unreachable;
    for (shares) |s| {
        w.writeInt(u16, s[0], .big) catch unreachable;
        w.writeInt(u16, @intCast(s[1].len), .big) catch unreachable;
        w.writeAll(s[1]) catch unreachable;
    }
    return w.buffered();
}

test "the_keys_are_post_quantum_with_whoever_offers_it_and_a_broken_offer_ends_the_connection" {
    const id = try Identity.generate(testing.io);
    const old = X25519.KeyPair.generate(testing.io);
    const new = MlKem.KeyPair.generate(testing.io);
    const both = new.public_key.toBytes() ++ old.public_key;
    // a number that is not below ML-KEM's 3329, and a point that gives no secret
    const too_big = @as([3]u8, @splat(0xff)) ++ both[3..].*;
    const no_point = new.public_key.toBytes() ++ @as([32]u8, @splat(0));
    const x = @backingInt(Group.X25519);
    const pq = @backingInt(Group.X25519MLKEM768);
    const Case = struct { shares: []const struct { u16, []const u8 }, group: Group = .X25519, err: Error = error.EndOfStream };
    for ([_]Case{
        .{ .shares = &.{.{ x, &old.public_key }} },
        .{ .shares = &.{ .{ 0x0a0a, "x" }, .{ x, &old.public_key }, .{ pq, &both } }, .group = .X25519MLKEM768 },
        .{ .shares = &.{.{ pq, &both }}, .group = .X25519MLKEM768 },
        .{ .shares = &.{ .{ pq, both[1..] }, .{ x, &old.public_key } }, .err = error.TlsIllegalParameter },
        .{ .shares = &.{ .{ pq, &too_big }, .{ x, &old.public_key } }, .err = error.TlsIllegalParameter },
        .{ .shares = &.{ .{ pq, &no_point }, .{ x, &old.public_key } }, .err = error.IdentityElement },
        .{ .shares = &.{.{ x, old.public_key[1..] }}, .err = error.TlsIllegalParameter },
        .{ .shares = &.{ .{ x, &old.public_key }, .{ x, &old.public_key } }, .err = error.TlsIllegalParameter },
        .{ .shares = &.{ .{ pq, &both }, .{ x, &old.public_key }, .{ pq, &both } }, .err = error.TlsIllegalParameter },
        .{ .shares = &.{.{ 0x0017, &@as([65]u8, @splat(4)) }}, .err = error.TlsHandshakeFailure },
        .{ .shares = &.{}, .err = error.TlsHandshakeFailure },
    }) |case| {
        var hello_buf: [4096]u8 = undefined;
        var in_buf: [tls.max_ciphertext_record_len]u8 = undefined;
        const hello = testHello(&hello_buf, case.shares);
        @memcpy(in_buf[0..hello.len], hello);
        var in: Io.Reader = .fixed(&in_buf);
        in.end = hello.len;
        var out_buf: [8192]u8 = undefined;
        var out: Io.Writer = .fixed(&out_buf);
        var c: Conn = undefined;
        var rb: [64]u8 = undefined;
        var wb: [64]u8 = undefined;
        // (a good one gets its answer, and then this phone says no more)
        try testing.expectError(case.err, c.accept(testing.io, &in, &out, &id, &rb, &wb));
        if (case.err != error.EndOfStream) {
            try testing.expectEqual(0, out.end);
            continue;
        }
        try testing.expectEqual(case.group, c.group);
        const len: u16 = if (case.group == .X25519) 32 else 1088 + 32;
        var want: [8]u8 = undefined;
        for ([_]u16{ ext_key_share, 4 + len, @backingInt(case.group), len }, 0..) |n, i| std.mem.writeInt(u16, want[2 * i ..][0..2], n, .big);
        // record, message, version, random, no session, suite, compression, extensions' length, version
        try testing.expectEqualSlices(u8, &want, out.buffered()[5 + 4 + 2 + 32 + 1 + 2 + 1 + 2 + 6 ..][0..8]);
    }
}

/// Answers one connection: its handshake, then its first line said back.
const TestSide = struct {
    group: ?Group = null,
    l: sock.Listener,
    id: *const Identity,

    fn run(s: *TestSide) void {
        const io = testing.io;
        const stop: std.atomic.Value(bool) = .init(false);
        const h = (s.l.acceptWithin(io, 10_000, &stop) catch return) orelse return;
        defer sock.closeHandle(h);
        var rbuf: [32 * 1024]u8 = undefined;
        var wbuf: [16 * 1024]u8 = undefined;
        var sk: sock.Socket = undefined;
        sk.init(io, h, &rbuf, &wbuf, 10_000);
        var in: [4096]u8 = undefined;
        var out: [4096]u8 = undefined;
        var c: Conn = undefined;
        c.accept(io, &sk.reader, &sk.writer, s.id, &in, &out) catch return;
        s.group = c.group;
        const line = c.reader.takeDelimiterInclusive('\n') catch return;
        c.writer.writeAll(line) catch return;
        c.writer.flush() catch return;
    }
};

test "a_record_holds_as_much_as_tls_allows_and_no_more" {
    const secret: [32]u8 = @splat(7);
    for ([_]usize{ 1, max_inner, max_inner + 1 }) |n| {
        var inner: [max_inner + 1]u8 = @splat('x');
        inner[n - 1] = ct_application_data;
        var record: [tls.max_ciphertext_record_len]u8 = undefined;
        record[0..3].* = .{ ct_application_data, 3, 3 };
        std.mem.writeInt(u16, record[3..5], @intCast(n + Aead.tag_length), .big);
        var keys: Keys = .from(secret);
        Aead.encrypt(record[5..][0..n], record[5 + n ..][0..Aead.tag_length], inner[0..n], record[0..5], keys.next(), keys.key);
        var in: Io.Reader = .fixed(record[0 .. 5 + n + Aead.tag_length]);
        var c: Conn = undefined;
        c.input = &in;
        c.read = .from(secret);
        if (n > max_inner) {
            try testing.expectError(error.TlsRecordOverflow, c.open());
        } else {
            try testing.expectEqual(ct_application_data, try c.open());
            try testing.expectEqual(n - 1, c.plain_end - c.plain_start);
        }
    }
}

test "the_standard_library_and_the_node_talk_over_post_quantum_keys" {
    const io = testing.io;
    const id = try Identity.generate(io);
    var side: TestSide = .{ .l = try .openOn(try Io.net.IpAddress.parse("127.0.0.1", 0)), .id = &id };
    defer side.l.close();
    const th = try std.Thread.spawn(.{}, TestSide.run, .{&side});
    {
        defer th.join();
        const stream = try (try Io.net.IpAddress.parse("127.0.0.1", side.l.port)).connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var bufs: [4][tls.max_ciphertext_record_len]u8 = undefined;
        var r = stream.reader(io, &bufs[0]);
        var w = stream.writer(io, &bufs[1]);
        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        io.random(&entropy);
        var client = try tls.Client.init(&r.interface, &w.interface, .{
            .host = .{ .explicit = "lantern.home" },
            .ca = .self_signed,
            .write_buffer = &bufs[2],
            .read_buffer = &bufs[3],
            .entropy = &entropy,
            .realtime_now = .{ .nanoseconds = 1_800_000_000 * std.time.ns_per_s },
        });
        try client.writer.writeAll("is anyone there?\n");
        try client.writer.flush();
        try w.interface.flush();
        try testing.expectEqualStrings("is anyone there?\n", try client.reader.takeDelimiterInclusive('\n'));
    }
    try testing.expectEqual(Group.X25519MLKEM768, side.group);
}

test "a_phone_with_the_older_keys_gets_in_and_one_whose_proof_is_wrong_does_not" {
    const io = testing.io;
    const id = try Identity.generate(io);
    for ([_]bool{ true, false }) |right| {
        var side: TestSide = .{ .l = try .openOn(try Io.net.IpAddress.parse("127.0.0.1", 0)), .id = &id };
        defer side.l.close();
        const th = try std.Thread.spawn(.{}, TestSide.run, .{&side});
        {
            defer th.join();
            const stream = try (try Io.net.IpAddress.parse("127.0.0.1", side.l.port)).connect(io, .{ .mode = .stream });
            defer stream.close(io);
            var bufs: [2][tls.max_ciphertext_record_len]u8 = undefined;
            var r = stream.reader(io, &bufs[0]);
            var w = stream.writer(io, &bufs[1]);
            // the phone's side, by hand: its hello, the node's, the keys
            const mine = X25519.KeyPair.generate(io);
            var hello_buf: [256]u8 = undefined;
            const hello = testHello(&hello_buf, &.{.{ @backingInt(Group.X25519), &mine.public_key }});
            var said = Sha256.init(.{});
            said.update(hello[5..]);
            try w.interface.writeAll(hello);
            try w.interface.flush();
            const head = (try r.interface.takeArray(5)).*;
            const answer = try r.interface.take(std.mem.readInt(u16, head[3..5], .big));
            said.update(answer);
            const secrets: Secrets = .from(&try X25519.scalarmult(mine.secret_key, answer[answer.len - 32 ..][0..32].*), said.peek());
            // (a phone reads with the node's keys and writes with its own)
            var c: Conn = undefined;
            c.input = &r.interface;
            c.output = &w.interface;
            c.read = .from(secrets.server);
            c.write = .from(secrets.client);
            try testing.expectEqual(ct_handshake, try c.open());
            said.update(c.plain[c.plain_start..c.plain_end]);
            const all = said.peek();
            var proof = [_]u8{ hs_finished, 0, 0, Sha256.digest_length } ++ tls.hmac(Hmac, &all, tls.hkdfExpandLabel(Hkdf, secrets.client, "finished", "", Hmac.key_length));
            if (!right) proof[proof.len - 1] ^= 1;
            try c.seal(ct_handshake, &proof);
            c.read = .from(tls.hkdfExpandLabel(Hkdf, secrets.master, "s ap traffic", &all, Sha256.digest_length));
            c.write = .from(tls.hkdfExpandLabel(Hkdf, secrets.master, "c ap traffic", &all, Sha256.digest_length));
            try c.seal(ct_application_data, "hello\n");
            try w.interface.flush();
            if (right) {
                try testing.expectEqual(ct_application_data, try c.open());
                try testing.expectEqualStrings("hello\n", c.plain[c.plain_start..c.plain_end]);
            } else if (c.open()) |_| return error.TestUnexpectedResult else |_| {}
        }
        try testing.expectEqual(if (right) Group.X25519 else null, side.group);
    }
}
