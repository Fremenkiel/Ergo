const std = @import("std");

const crypto = std.crypto;
const base64 = std.base64;
const Base64Encoder = base64.standard.Encoder;
const Base64Decoder = base64.standard.Decoder;
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const testing = std.testing;

pub const SASL = struct {
    pub const Error = Allocator.Error;

    allocator: Allocator,
    client_first_message: []u8,
    auth_message: ?[]const u8 = null,
    salted_password: ?[32]u8 = null,
    server_response: ?ServerResponse = null,

    pub fn init(allocator: Allocator, io: Io) Error!SASL {
        var nonce: [18]u8 = undefined;
        std.Io.random(io, &nonce);

        var client_first_message = try allocator.alloc(u8, 32);
        client_first_message[0] = 'n';
        client_first_message[1] = ',';
        client_first_message[2] = ',';
        client_first_message[3] = 'n';
        client_first_message[4] = '=';
        client_first_message[5] = ',';
        client_first_message[6] = 'r';
        client_first_message[7] = '=';
        _ = Base64Encoder.encode(client_first_message[8..], &nonce);

        return .{
            .allocator = allocator,
            .client_first_message = client_first_message,
        };
    }

    pub fn deinit(self: *@This()) void {
        self.allocator.free(self.client_first_message);

        if (self.server_response) |server_response| {
            defer self.allocator.free(server_response.raw);
        }

        if (self.auth_message) |auth_message| {
            defer self.allocator.free(auth_message);
        }
    }

    pub const ServerResponseError = error{
    InvalidLength,
    InvalidNoncePrefix,
    MissingSalt,
    InvalidSaltPrefix,
    MissingIterations,
    InvalidIterationPrefix,
    InvalidIteration
    } || Allocator.Error;

    pub fn serverResponse(self: *SASL, data: []const u8) ServerResponseError!void {
        if (data.len < 8) {
            return ServerResponseError.InvalidLength;
        }

        // Specification states the attribute positions are fixed, so we expect r=X,s=Y,i=Z
        if (data[0] != 'r' or data[1] != '=') {
            return ServerResponseError.InvalidNoncePrefix;
        }

        const owned = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(owned);

        var res = ServerResponse{
            .raw = owned,
            .nonce = undefined,
            .base64_salt = undefined,
            .iterations = undefined,
        };

        var pos: usize = 2;
        {
            const sep = std.mem.indexOfScalarPos(u8, owned, pos, ',') orelse return ServerResponseError.MissingSalt;
            res.nonce = owned[2..sep];
            pos = sep + 1;
        }

        {
            const value_start = pos + 2;
            if (owned.len < value_start or owned[pos] != 's' or owned[pos + 1] != '=') {
                return ServerResponseError.InvalidSaltPrefix;
            }
            pos = value_start;

            const sep = std.mem.indexOfScalarPos(u8, owned, pos, ',') orelse return ServerResponseError.MissingIterations;
            res.base64_salt = owned[pos..sep];
            pos = sep + 1;
        }

        {
            const value_start = pos + 2;
            if (owned.len < value_start or owned[pos] != 'i' or owned[pos + 1] != '=') {
                return ServerResponseError.InvalidIterationPrefix;
            }
            pos = value_start;
            const sep = std.mem.indexOfScalarPos(u8, owned, pos, ',') orelse owned.len;
            res.iterations = std.fmt.parseInt(u32, owned[pos..sep], 10) catch return ServerResponseError.InvalidIteration;
        }

        if (self.server_response) |server_response| {
            self.allocator.free(server_response.raw);
            self.server_response = null;
        }

        self.server_response = res;
    }

    pub const ClientFinalMessageError = error{
    MissingServerResponse,
    } || Allocator.Error || base64.Error || crypto.errors.OutputTooLongError || crypto.errors.WeakParametersError;

    pub fn clientFinalMessage(self: *SASL, password: []const u8) ClientFinalMessageError![]const u8 {
        const sr = self.server_response orelse return ClientFinalMessageError.MissingServerResponse;

        const salt = try self.allocator.alloc(u8, try Base64Decoder.calcSizeForSlice(sr.base64_salt));
        defer self.allocator.free(salt);
        try Base64Decoder.decode(salt, sr.base64_salt);

        const unproved = try self.allocator.print("c=biws,r={s}", .{sr.nonce});
        defer self.allocator.free(unproved);

        const auth_message = try self.allocator.print("{s},{s},{s}", .{ self.client_first_message[3..], sr.raw, unproved });

        const salted_password = blk: {
            var buf: [32]u8 = undefined;
            try crypto.pwhash.pbkdf2(&buf, password, salt, sr.iterations, crypto.auth.hmac.sha2.HmacSha256);
            break :blk buf;
        };

        const proof = blk: {
            var client_key: [32]u8 = undefined;
            crypto.auth.hmac.sha2.HmacSha256.create(&client_key, "Client Key", &salted_password);

            var stored_key: [32]u8 = undefined;
            crypto.hash.sha2.Sha256.hash(&client_key, &stored_key, .{});

            var client_signature: [32]u8 = undefined;
            crypto.auth.hmac.sha2.HmacSha256.create(&client_signature, auth_message, &stored_key);

            var proof: [32]u8 = undefined;
            for (client_key, client_signature, 0..) |ck, cs, i| {
                proof[i] = ck ^ cs;
            }

            var encoded_proof: [44]u8 = undefined;
            _ = Base64Encoder.encode(&encoded_proof, &proof);
            break :blk encoded_proof;
        };

        self.auth_message = auth_message;
        self.salted_password = salted_password;
        return self.allocator.print("{s},p={s}", .{ unproved, proof });
    }

    pub const VerifyServerFinalError = error{
    InvalidLength,
    MissingAutMessage,
    MissingSaltedPassword,
    InvalidServerSignature
    };

    pub fn verifyServerFinal(self: *SASL, data: []const u8) VerifyServerFinalError!void {
        if (data.len < 46) {
            return VerifyServerFinalError.InvalidLength;
        }
        const auth_message = self.auth_message orelse return VerifyServerFinalError.MissingAutMessage;
        const salted_password = if (self.salted_password) |*sp| sp else return VerifyServerFinalError.MissingSaltedPassword;

        const computed_signature = blk: {
            var server_key: [32]u8 = undefined;
            crypto.auth.hmac.sha2.HmacSha256.create(&server_key, "Server Key", salted_password);

            var server_signature: [32]u8 = undefined;
            crypto.auth.hmac.sha2.HmacSha256.create(&server_signature, auth_message, &server_key);

            var encoded_signature: [44]u8 = undefined;
            _ = Base64Encoder.encode(&encoded_signature, &server_signature);
            break :blk encoded_signature;
        };

        if (std.mem.eql(u8, &computed_signature, data[2..]) == false) {
            return VerifyServerFinalError.InvalidServerSignature;
        }
    }
};

pub const ServerResponse = struct {
    raw: []const u8,
    nonce: []const u8,
    base64_salt: []const u8,
    iterations: u32,
};

test "SASL: init" {
    const allocator = testing.allocator;
    const io = testing.io;

    var sasl1 = try SASL.init(allocator, io);
    defer sasl1.deinit();

    var sasl2 = try SASL.init(allocator, io);
    defer sasl2.deinit();

    var sasl3 = try SASL.init(allocator, io);
    defer sasl3.deinit();

    var sasl4 = try SASL.init(allocator, io);
    defer sasl4.deinit();

    try testing.expectEqualStrings("n,,n=,r=", sasl1.client_first_message[0..8]);

    try testing.expectEqualStrings("n,,n=,r=", sasl2.client_first_message[0..8]);

    try testing.expectEqualStrings("n,,n=,r=", sasl3.client_first_message[0..8]);

    try testing.expectEqualStrings("n,,n=,r=", sasl4.client_first_message[0..8]);

    // TODO: Redo this
    // The nonce should be random. It's unlikely that if we generate 4, we'd get
    // the same value at a given byte.
    const nonce1 = sasl1.client_first_message[8..];
    const nonce2 = sasl2.client_first_message[8..];
    const nonce3 = sasl3.client_first_message[8..];
    const nonce4 = sasl4.client_first_message[8..];
    for (0..18) |i| {
        try testing.expectEqual(true, nonce1[i] != nonce2[i] or
            nonce2[i] != nonce3[i] or
            nonce1[i] != nonce3[i] or
            nonce3[i] != nonce4[i] or
            nonce1[i] != nonce4[i] or
            nonce2[i] != nonce4[i]);
    }
}

test "SASL: serverResponse invalid" {
    const allocator = testing.allocator;
    const io = testing.io;

    //invalid response
    const InvalidTest = struct {
        input: []const u8,
        expected: anyerror,
    };

    const test_cases = [_]InvalidTest{
        .{ .input = "", .expected = error.InvalidLength },
        .{ .input = "r", .expected = error.InvalidLength },
        .{ .input = "r=", .expected = error.InvalidLength },
        .{ .input = "s=abc,r=123,i=32", .expected = error.InvalidNoncePrefix },
        .{ .input = "r=abc123,i=32,s=aaa", .expected = error.InvalidSaltPrefix },
        .{ .input = "r=abc123,s=aaa,x=32", .expected = error.InvalidIterationPrefix },
        .{ .input = "r=abc123", .expected = error.MissingSalt },
        .{ .input = "r=abc123,s=aaaa", .expected = error.MissingIterations },
        .{ .input = "r=abc123,s=aaaa,i=123a", .expected = error.InvalidIteration },
    };

    var sasl = try SASL.init(allocator, io);
    defer sasl.deinit();

    for (test_cases) |tc| {
        try testing.expectError(tc.expected, sasl.serverResponse(tc.input));

        try testing.expectEqual(null, sasl.server_response);
    }
}

test "SASL: serverResponse" {
    const allocator = testing.allocator;
    const io = testing.io;

    var sasl = try SASL.init(allocator, io);
    defer sasl.deinit();

    try sasl.serverResponse("r=abc123,s=aaaaxa,i=4096");
    try testing.expectEqualStrings("abc123", sasl.server_response.?.nonce);
    try testing.expectEqualStrings("aaaaxa", sasl.server_response.?.base64_salt);
    try testing.expectEqual(4096, sasl.server_response.?.iterations);
}
