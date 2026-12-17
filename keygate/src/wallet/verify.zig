//! The checks a transaction from Kamino's API must pass before it is
//! signed (design, "How a move is made safely", step 2). Pure: it reads a
//! decoded transaction, its resolved accounts and what was asked, and
//! says ok with a short summary, or refuses with a plain reason naming
//! the instruction. Anything not on the lists below refuses.
//!
//! Account positions are from Kamino's IDLs in Kamino-Finance/klend-sdk
//! src/idl/klend.json (version 1.25.0) and src/idl/kvault.json (2.2.2),
//! read 2026-12-17; refresh_reserves_batch's account groups from klend
//! programs/klend/src/handlers/handler_refresh_reserves_batch.rs. Token
//! tags from solana-program/token interface/src/instruction.rs (the same in
//! token-2022), System from anza-xyz/solana-sdk system-interface (u32 LE
//! tag), ATA from solana-program/associated-token-account, Compute Budget
//! from anza-xyz/solana-sdk compute-budget-interface (u8 tag, borsh).
const std = @import("std");
const sol = @import("solana.zig");
const Pubkey = sol.Pubkey;

pub const Kind = enum {
    klend_deposit,
    klend_withdraw,
    kvault_deposit,
    kvault_withdraw,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .klend_deposit => "klend deposit",
            .klend_withdraw => "klend withdraw",
            .kvault_deposit => "kvault deposit",
            .kvault_withdraw => "kvault withdraw",
        };
    }

    fn isKlend(k: Kind) bool {
        return k == .klend_deposit or k == .klend_withdraw;
    }
};

/// What was asked of Kamino's API.
pub const Request = struct {
    kind: Kind,
    wallet: Pubkey,
    /// klend: the lending market and the reserve.
    market: Pubkey = .zero,
    reserve: Pubkey = .zero,
    /// kvault: the vault (its state account) and its shares mint (the
    /// vault state's sharesMint); both required for the kvault kinds.
    vault: Pubkey = .zero,
    shares_mint: Pubkey = .zero,
    /// The token moved (the vault's or reserve's liquidity token).
    mint: Pubkey,
    /// What was asked, in base units: for the deposits and the klend
    /// withdraw, of `mint`; for the kvault withdraw, of the vault's shares
    /// (what the API is sent; u64 max: all). A deposit, and the kvault
    /// withdraw's shares, may not exceed it.
    amount: u64,
    /// The highest compute-unit price, in micro-lamports.
    max_cu_price: u64,
    /// The most lamports all new accounts together may be given.
    rent_cap: u64,
};

pub const Verdict = struct {
    ok: bool,
    /// The instruction a refusal is about; null: the whole transaction.
    instruction: ?usize = null,
    buf: [320]u8 = undefined,
    len: usize = 0,

    /// The summary, or the reason for the refusal.
    pub fn text(v: *const Verdict) []const u8 {
        return v.buf[0..v.len];
    }

    fn make(ok: bool, ix: ?usize, comptime fmt: []const u8, args: anytype) Verdict {
        var v: Verdict = .{ .ok = ok, .instruction = ix };
        var w: std.Io.Writer = .fixed(&v.buf);
        if (ix) |i| w.print("instruction {d}: ", .{i}) catch {};
        w.print(fmt, args) catch {};
        v.len = w.end;
        return v;
    }
};

const Refusal = error{Refused};

const Checker = struct {
    tx: sol.Transaction,
    accounts: []const sol.Account,
    req: Request,
    verdict: Verdict = .{ .ok = false },
    /// The index of the deposit or withdraw instruction.
    main: ?usize = null,
    main_amount: u64 = 0,
    cu_limit: ?u32 = null,
    cu_price: ?u64 = null,
    transferred: u128 = 0,
    created: u128 = 0,
    wsol_ata: ?Pubkey = null,
    /// The positions of the current instruction's accounts that were
    /// checked to be the wallet; it may appear nowhere else.
    wallet_at: std.StaticBitSet(256) = .empty,

    fn refuse(c: *Checker, ix: ?usize, comptime fmt: []const u8, args: anytype) Refusal {
        c.verdict = .make(false, ix, fmt, args);
        return error.Refused;
    }

    /// The key at position `pos` of instruction `i`'s accounts.
    fn at(c: *Checker, i: usize, pos: usize) Refusal!Pubkey {
        const ix = c.tx.message.instructions[i];
        if (pos >= ix.accounts.len) return c.refuse(i, "account {d} is missing", .{pos});
        const idx = ix.accounts[pos];
        if (idx >= c.accounts.len) return c.refuse(i, "account index {d} is past the account list", .{idx});
        return c.accounts[idx].key;
    }

    /// Instruction `i`'s account `pos` must be `want`.
    fn expect(c: *Checker, i: usize, pos: usize, name: []const u8, want: Pubkey, what: []const u8) Refusal!void {
        const got = try c.at(i, pos);
        if (!got.eql(want)) return c.refuse(i, "{s} is {f}, not {s} {f}", .{ name, got, what, want });
        if (want.eql(c.req.wallet) and pos < 256) c.wallet_at.set(pos);
    }

    /// The wallet may be passed only where a check named it: never among
    /// an instruction's other or remaining accounts.
    fn walletOnlyWhereNamed(c: *Checker, i: usize) Refusal!void {
        for (c.tx.message.instructions[i].accounts, 0..) |idx, pos| {
            if (idx < c.accounts.len and c.accounts[idx].key.eql(c.req.wallet) and !(pos < 256 and c.wallet_at.isSet(pos)))
                return c.refuse(i, "the wallet is passed as account {d}, where it has no business", .{pos});
        }
    }

    /// Instruction `i`'s account `pos` must be Token or Token-2022; which one.
    fn tokenProgram(c: *Checker, i: usize, pos: usize, name: []const u8) Refusal!Pubkey {
        const p = try c.at(i, pos);
        if (!(p.eql(sol.token_program) or p.eql(sol.token_2022_program))) return c.refuse(i, "{s} is {f}, not Token or Token-2022", .{ name, p });
        return p;
    }

    /// Instruction `i`'s account `pos` must be the wallet's associated
    /// token account for `mint`, under the token program at `prog_pos`.
    fn walletAta(c: *Checker, i: usize, pos: usize, name: []const u8, mint: Pubkey, prog_pos: usize) Refusal!void {
        const prog = try c.tokenProgram(i, prog_pos, "the token program");
        try c.expect(i, pos, name, sol.associatedTokenAddress(c.req.wallet, prog, mint), "the wallet's associated token account");
    }

    /// The fixed programs and sysvars Kamino's instructions name.
    fn systemProgram(c: *Checker, i: usize, pos: usize) Refusal!void {
        try c.expect(i, pos, "the System program", sol.system_program, "the System program");
    }

    fn rent(c: *Checker, i: usize, pos: usize) Refusal!void {
        try c.expect(i, pos, "the rent sysvar", sol.sysvar_rent, "the rent sysvar");
    }

    fn farms(c: *Checker, i: usize, pos: usize) Refusal!void {
        try c.expect(i, pos, "the farms program", sol.kfarms_program, "Kamino Farms");
    }

    fn instructionsSysvar(c: *Checker, i: usize, pos: usize) Refusal!void {
        try c.expect(i, pos, "the instructions sysvar", sol.sysvar_instructions, "the instructions sysvar");
    }

    fn count(c: *Checker, i: usize, n: usize, exact: bool) Refusal!void {
        const have = c.tx.message.instructions[i].accounts.len;
        if (have < n or (exact and have != n)) return c.refuse(i, "{d} accounts where {s}{d} are expected", .{ have, if (exact) "" else "at least ", n });
    }

    fn dataLen(c: *Checker, i: usize, n: usize, what: []const u8) Refusal!void {
        const have = c.tx.message.instructions[i].data.len;
        if (have != n) return c.refuse(i, "{s} with {d} bytes of data, not {d}", .{ what, have, n });
    }

    fn setMain(c: *Checker, i: usize, kind: Kind, what: []const u8) Refusal!void {
        if (c.req.kind != kind) return c.refuse(i, "a {s} in a {s} request", .{ what, c.req.kind.label() });
        if (c.main) |m| return c.refuse(i, "a second deposit or withdraw (the first is instruction {d})", .{m});
        c.main = i;
    }

    fn run(c: *Checker) Refusal!void {
        const m = c.tx.message;
        const req = c.req;
        if (c.accounts.len != m.accountCount()) return c.refuse(null, "the resolved accounts ({d}) do not match the message ({d})", .{ c.accounts.len, m.accountCount() });
        for (m.account_keys, 0..) |k, i| if (!c.accounts[i].key.eql(k)) return c.refuse(null, "the resolved accounts do not match the message", .{});
        if (m.header.num_required_signatures != 1 or c.tx.signatures.len != 1)
            return c.refuse(null, "{d} signatures are required; only the wallet's may be", .{m.header.num_required_signatures});
        if (!m.account_keys[0].eql(req.wallet)) return c.refuse(null, "the fee payer is {f}, not the wallet {f}", .{ m.account_keys[0], req.wallet });
        for (c.accounts, 0..) |a, i| if (i > 0 and a.signer) return c.refuse(null, "account {f} is a signer besides the wallet", .{a.key});
        if (!c.accounts[0].signer or !c.accounts[0].writable) return c.refuse(null, "the wallet is not the writable signer", .{});

        for (m.instructions, 0..) |ix, i| {
            if (ix.program_id_index >= m.account_keys.len) return c.refuse(i, "the program is not a static account", .{});
            const p = m.account_keys[ix.program_id_index];
            c.wallet_at = .empty;
            if (p.eql(sol.klend_program)) {
                try c.klend(i);
            } else if (p.eql(sol.kvault_program)) {
                try c.kvault(i);
            } else if (p.eql(sol.compute_budget_program)) {
                try c.computeBudget(i);
            } else if (p.eql(sol.token_program) or p.eql(sol.token_2022_program)) {
                try c.token(i, if (p.eql(sol.token_program)) "Token" else "Token-2022");
            } else if (p.eql(sol.associated_token_program)) {
                try c.ata(i);
            } else if (p.eql(sol.system_program)) {
                try c.system(i);
            } else if (p.eql(sol.address_lookup_table_program)) {
                try c.lookupTable(i);
            } else {
                return c.refuse(i, "program {f} ({s}) is not allowed", .{ p, programName(p) });
            }
            try c.walletOnlyWhereNamed(i);
        }
        if (c.main == null) return c.refuse(null, "there is no {s} instruction", .{req.kind.label()});

        const target = if (req.kind.isKlend()) req.reserve else req.vault;
        // the unit of the instruction's amount
        const unit = switch (req.kind) {
            .klend_deposit, .kvault_deposit => "base units of the token",
            .klend_withdraw => "collateral units",
            .kvault_withdraw => "shares",
        };
        c.verdict = .make(true, null, "{s} of {d} {s} {f} ({s} {f}), {d} instructions, compute-unit price {d} micro-lamports", .{
            req.kind.label(),
            c.main_amount,
            unit,
            req.mint,
            if (req.kind.isKlend()) "reserve" else "vault",
            target,
            m.instructions.len,
            c.cu_price orelse 0,
        });
    }

    fn klend(c: *Checker, i: usize) Refusal!void {
        const data = c.tx.message.instructions[i].data;
        if (data.len < 8) return c.refuse(i, "klend instruction with {d} bytes of data", .{data.len});
        const d = data[0..8].*;
        const req = c.req;
        const ix = sol.klend_ix;
        const eq = std.mem.eql;
        // In a kvault request only the refreshes are allowed, on any market:
        // a vault's reserves may be in several, and refreshing moves nothing.
        if (eq(u8, &d, &ix.deposit_v2) or eq(u8, &d, &ix.withdraw_v2)) {
            const deposit = eq(u8, &d, &ix.deposit_v2);
            const what = if (deposit) "klend deposit" else "klend withdraw";
            try c.setMain(i, if (deposit) .klend_deposit else .klend_withdraw, what);
            try c.dataLen(i, 16, what);
            try c.count(i, 17, true);
            try c.expect(i, 0, "the owner", req.wallet, "the wallet");
            try c.expect(i, 2, "the lending market", req.market, "the requested");
            try c.expect(i, 4, "the reserve", req.reserve, "the requested");
            try c.expect(i, 5, "the reserve's liquidity mint", req.mint, "the requested");
            // 9 userSourceLiquidity / userDestinationLiquidity, 11
            // collateralTokenProgram, 12 liquidityTokenProgram, 13
            // instructionSysvarAccount, 16 farmsProgram
            _ = try c.tokenProgram(i, 11, "the collateral token program");
            _ = try c.tokenProgram(i, 12, "the liquidity token program");
            try c.instructionsSysvar(i, 13);
            try c.farms(i, 16);
            // a withdrawal's tokens go to the wallet's own token account
            if (!deposit) try c.walletAta(i, 9, "the destination of the token", req.mint, 12);
            c.main_amount = std.mem.readInt(u64, data[8..16], .little);
            // the withdraw's amount is in collateral units, not comparable
            if (deposit and c.main_amount > req.amount) return c.refuse(i, "deposits {d}, more than the {d} asked", .{ c.main_amount, req.amount });
        } else if (eq(u8, &d, &ix.refresh_reserve)) {
            try c.dataLen(i, 8, "refresh_reserve");
            try c.count(i, 6, true);
            if (req.kind.isKlend()) try c.expect(i, 1, "the lending market", req.market, "the requested");
        } else if (eq(u8, &d, &ix.refresh_reserves_batch)) {
            try c.dataLen(i, 9, "refresh_reserves_batch");
            if (data[8] > 1) return c.refuse(i, "refresh_reserves_batch with a bool of {d}", .{data[8]});
            // groups: reserve, market, and with prices four price accounts
            const group: usize = if (data[8] == 1) 2 else 6;
            const n = c.tx.message.instructions[i].accounts.len;
            if (n == 0 or n % group != 0) return c.refuse(i, "refresh_reserves_batch with {d} accounts, not groups of {d}", .{ n, group });
            if (req.kind.isKlend()) {
                var g: usize = 0;
                while (g < n) : (g += group) try c.expect(i, g + 1, "a lending market", req.market, "the requested");
            }
        } else if (!req.kind.isKlend()) {
            return c.refuse(i, "klend instruction {s} in a {s} request", .{ std.fmt.bytesToHex(d, .lower), req.kind.label() });
        } else if (eq(u8, &d, &ix.refresh_obligation)) {
            try c.dataLen(i, 8, "refresh_obligation");
            try c.count(i, 2, false);
            try c.expect(i, 0, "the lending market", req.market, "the requested");
        } else if (eq(u8, &d, &ix.init_obligation)) {
            try c.dataLen(i, 10, "init_obligation");
            try c.count(i, 9, true);
            try c.expect(i, 0, "the obligation owner", req.wallet, "the wallet");
            try c.expect(i, 1, "the fee payer", req.wallet, "the wallet");
            try c.expect(i, 3, "the lending market", req.market, "the requested");
            try c.rent(i, 7);
            try c.systemProgram(i, 8);
        } else if (eq(u8, &d, &ix.init_user_metadata)) {
            try c.dataLen(i, 40, "init_user_metadata");
            try c.count(i, 6, true);
            try c.expect(i, 0, "the owner", req.wallet, "the wallet");
            try c.expect(i, 1, "the fee payer", req.wallet, "the wallet");
            try c.rent(i, 4);
            try c.systemProgram(i, 5);
        } else if (eq(u8, &d, &ix.init_obligation_farms_for_reserve)) {
            try c.dataLen(i, 9, "init_obligation_farms_for_reserve");
            try c.count(i, 11, true);
            try c.expect(i, 0, "the payer", req.wallet, "the wallet");
            try c.expect(i, 1, "the owner", req.wallet, "the wallet");
            try c.expect(i, 7, "the lending market", req.market, "the requested");
            try c.farms(i, 8);
            try c.rent(i, 9);
            try c.systemProgram(i, 10);
        } else if (eq(u8, &d, &ix.refresh_obligation_farms_for_reserve)) {
            try c.dataLen(i, 9, "refresh_obligation_farms_for_reserve");
            try c.count(i, 10, true);
            try c.expect(i, 0, "the crank", req.wallet, "the wallet");
            try c.expect(i, 6, "the lending market", req.market, "the requested");
            try c.farms(i, 7);
            try c.rent(i, 8);
            try c.systemProgram(i, 9);
        } else {
            return c.refuse(i, "klend instruction {s} is not allowed", .{std.fmt.bytesToHex(d, .lower)});
        }
    }

    fn kvault(c: *Checker, i: usize) Refusal!void {
        const data = c.tx.message.instructions[i].data;
        if (data.len < 8) return c.refuse(i, "kvault instruction with {d} bytes of data", .{data.len});
        const d = data[0..8].*;
        const req = c.req;
        const ix = sol.kvault_ix;
        const eq = std.mem.eql;
        if (eq(u8, &d, &ix.deposit)) {
            try c.setMain(i, .kvault_deposit, "kvault deposit");
            try c.dataLen(i, 16, "kvault deposit");
            try c.count(i, 13, false);
            try c.expect(i, 0, "the user", req.wallet, "the wallet");
            try c.expect(i, 1, "the vault", req.vault, "the requested");
            try c.expect(i, 3, "the token mint", req.mint, "the requested");
            try c.expect(i, 5, "the shares mint", req.shares_mint, "the vault's");
            // (kvault.json 2.2.2) 7 userSharesAta, 8 klendProgram, 9
            // tokenProgram, 10 sharesTokenProgram, 12 program
            try c.expect(i, 8, "the Kamino Lending program", sol.klend_program, "Kamino Lending");
            _ = try c.tokenProgram(i, 9, "the token program");
            try c.walletAta(i, 7, "the wallet's shares account", req.shares_mint, 10);
            try c.expect(i, 12, "the Kamino vaults program", sol.kvault_program, "Kamino vaults");
            c.main_amount = std.mem.readInt(u64, data[8..16], .little);
            if (c.main_amount > req.amount) return c.refuse(i, "deposits {d}, more than the {d} asked", .{ c.main_amount, req.amount });
        } else if (eq(u8, &d, &ix.withdraw) or eq(u8, &d, &ix.withdraw_from_available)) {
            const full = eq(u8, &d, &ix.withdraw);
            const what = if (full) "kvault withdraw" else "kvault withdraw_from_available";
            try c.setMain(i, .kvault_withdraw, what);
            try c.dataLen(i, 16, what);
            try c.count(i, if (full) 25 else 14, false);
            try c.expect(i, 0, "the user", req.wallet, "the wallet");
            try c.expect(i, 1, "the vault", req.vault, "the requested");
            try c.expect(i, 6, "the token mint", req.mint, "the requested");
            try c.expect(i, 8, "the shares mint", req.shares_mint, "the vault's");
            if (full) try c.expect(i, 14, "the vault (reserve accounts)", req.vault, "the requested");
            // (kvault.json 2.2.2) 5 userTokenAta, 7 userSharesAta, 9
            // tokenProgram, 10 sharesTokenProgram, 11 klendProgram, 13
            // program; withdraw adds 21 reserveCollateralTokenProgram, 22
            // instructionSysvarAccount, 24 program
            try c.walletAta(i, 5, "the destination of the token", req.mint, 9);
            try c.walletAta(i, 7, "the wallet's shares account", req.shares_mint, 10);
            try c.expect(i, 11, "the Kamino Lending program", sol.klend_program, "Kamino Lending");
            try c.expect(i, 13, "the Kamino vaults program", sol.kvault_program, "Kamino vaults");
            if (full) {
                _ = try c.tokenProgram(i, 21, "the collateral token program");
                try c.instructionsSysvar(i, 22);
                try c.expect(i, 24, "the Kamino vaults program", sol.kvault_program, "Kamino vaults");
            }
            c.main_amount = std.mem.readInt(u64, data[8..16], .little);
            if (c.main_amount > req.amount) return c.refuse(i, "withdraws {d} shares, more than the {d} asked", .{ c.main_amount, req.amount });
        } else {
            return c.refuse(i, "kvault instruction {s} is not allowed", .{std.fmt.bytesToHex(d, .lower)});
        }
    }

    fn computeBudget(c: *Checker, i: usize) Refusal!void {
        const data = c.tx.message.instructions[i].data;
        if (data.len == 0) return c.refuse(i, "Compute Budget instruction without data", .{});
        switch (data[0]) {
            2 => {
                try c.dataLen(i, 5, "SetComputeUnitLimit");
                if (c.cu_limit != null) return c.refuse(i, "a second SetComputeUnitLimit", .{});
                c.cu_limit = std.mem.readInt(u32, data[1..5], .little);
            },
            3 => {
                try c.dataLen(i, 9, "SetComputeUnitPrice");
                if (c.cu_price != null) return c.refuse(i, "a second SetComputeUnitPrice", .{});
                const price = std.mem.readInt(u64, data[1..9], .little);
                if (price > c.req.max_cu_price) return c.refuse(i, "compute-unit price {d} micro-lamports is above the limit {d}", .{ price, c.req.max_cu_price });
                c.cu_price = price;
            },
            else => return c.refuse(i, "Compute Budget instruction {d} is not allowed", .{data[0]}),
        }
    }

    fn token(c: *Checker, i: usize, name: []const u8) Refusal!void {
        const data = c.tx.message.instructions[i].data;
        if (data.len == 0) return c.refuse(i, "{s} instruction without data", .{name});
        const w = c.req.wallet;
        switch (data[0]) {
            17 => {
                try c.dataLen(i, 1, "SyncNative");
                try c.count(i, 1, true);
            },
            9 => {
                try c.dataLen(i, 1, "CloseAccount");
                try c.count(i, 3, true);
                try c.expect(i, 1, "CloseAccount's destination", w, "the wallet");
                try c.expect(i, 2, "CloseAccount's authority", w, "the wallet");
            },
            18 => {
                try c.dataLen(i, 33, "InitializeAccount3");
                try c.count(i, 2, true);
                const owner: Pubkey = .{ .bytes = data[1..33].* };
                if (!owner.eql(w)) return c.refuse(i, "InitializeAccount3 for owner {f}, not the wallet", .{owner});
            },
            else => return c.refuse(i, "{s} {s} ({d}) is not allowed", .{ name, tokenName(data[0]), data[0] }),
        }
    }

    fn ata(c: *Checker, i: usize) Refusal!void {
        const data = c.tx.message.instructions[i].data;
        // empty data is Create (the program's processor.rs)
        if (data.len > 1 or (data.len == 1 and data[0] > 1))
            return c.refuse(i, "Associated Token Account instruction {d} is not allowed", .{if (data.len > 0) data[0] else 0});
        try c.count(i, 6, false);
        try c.expect(i, 0, "the payer", c.req.wallet, "the wallet");
        try c.expect(i, 2, "the new account's owner", c.req.wallet, "the wallet");
        try c.systemProgram(i, 4);
        _ = try c.tokenProgram(i, 5, "the token program");
    }

    /// The wallet's own lookup table (init_user_metadata takes one), from
    /// anza-xyz/solana-sdk address-lookup-table-interface/src/instruction.rs:
    /// a bincode enum, u32 LE tag.
    /// - CreateLookupTable (0) { recent_slot u64, bump_seed u8 }: accounts
    ///   0 the table (the PDA of [authority, recent_slot LE] with the bump),
    ///   1 authority, 2 payer, 3 System program.
    /// - ExtendLookupTable (2) { new_addresses: Vec<Pubkey> (u64 LE count) }:
    ///   accounts 0 the table, 1 authority, and optionally 2 payer,
    ///   3 System program.
    /// Authority and payer must be the wallet. The rent they take is
    /// counted under the rent cap at 6,960 lamports a byte with 128 bytes
    /// of overhead (anza-xyz/solana-sdk rent/src/lib.rs
    /// DEFAULT_LAMPORTS_PER_BYTE, ACCOUNT_STORAGE_OVERHEAD).
    fn lookupTable(c: *Checker, i: usize) Refusal!void {
        const data = c.tx.message.instructions[i].data;
        if (data.len < 4) return c.refuse(i, "Address Lookup Table instruction with {d} bytes of data", .{data.len});
        const req = c.req;
        const per_byte: u128 = 6_960;
        switch (std.mem.readInt(u32, data[0..4], .little)) {
            0 => {
                try c.dataLen(i, 13, "CreateLookupTable");
                try c.count(i, 4, true);
                try c.expect(i, 1, "the table's authority", req.wallet, "the wallet");
                try c.expect(i, 2, "the payer", req.wallet, "the wallet");
                try c.expect(i, 3, "the System program", sol.system_program, "the");
                const table = sol.createProgramAddress(&.{ &req.wallet.bytes, data[4..12], data[12..13] }, sol.address_lookup_table_program) catch
                    return c.refuse(i, "CreateLookupTable with a bump that gives no table address", .{});
                try c.expect(i, 0, "the table", table, "the wallet's table");
                c.created += per_byte * (128 + sol.lookup_table_meta_size);
            },
            2 => {
                if (data.len < 12) return c.refuse(i, "ExtendLookupTable with {d} bytes of data", .{data.len});
                const n = std.mem.readInt(u64, data[4..12], .little);
                if (n == 0 or n > sol.lookup_table_max_addresses or data.len != 12 + 32 * n)
                    return c.refuse(i, "ExtendLookupTable with {d} bytes of data for {d} addresses", .{ data.len, n });
                const have = c.tx.message.instructions[i].accounts.len;
                if (have != 2 and have != 4) return c.refuse(i, "{d} accounts where 2 or 4 are expected", .{have});
                try c.expect(i, 1, "the table's authority", req.wallet, "the wallet");
                if (have == 4) {
                    try c.expect(i, 2, "the payer", req.wallet, "the wallet");
                    try c.expect(i, 3, "the System program", sol.system_program, "the");
                }
                c.created += per_byte * 32 * n;
            },
            else => |t| return c.refuse(i, "Address Lookup Table instruction {d} is not allowed", .{t}),
        }
        if (c.created > req.rent_cap) return c.refuse(i, "new accounts get {d} lamports in all, more than the rent cap {d}", .{ c.created, req.rent_cap });
    }

    fn system(c: *Checker, i: usize) Refusal!void {
        const data = c.tx.message.instructions[i].data;
        if (data.len < 4) return c.refuse(i, "System instruction with {d} bytes of data", .{data.len});
        const req = c.req;
        switch (std.mem.readInt(u32, data[0..4], .little)) {
            2 => {
                try c.dataLen(i, 12, "System Transfer");
                try c.count(i, 2, true);
                try c.expect(i, 0, "the sender", req.wallet, "the wallet");
                const wsol = c.wsol_ata orelse sol.associatedTokenAddress(req.wallet, sol.token_program, sol.native_mint);
                c.wsol_ata = wsol;
                try c.expect(i, 1, "the recipient", wsol, "the wallet's wrapped SOL account");
                c.transferred += std.mem.readInt(u64, data[4..12], .little);
                // only a deposit wraps SOL; a withdraw may fund rent only
                const deposit = req.kind == .klend_deposit or req.kind == .kvault_deposit;
                const asked: u64 = if (deposit) req.amount else 0;
                const cap = @as(u128, asked) + req.rent_cap;
                if (c.transferred > cap) return c.refuse(i, "transfers {d} lamports in all, more than the {d} asked plus the rent cap {d}", .{ c.transferred, asked, req.rent_cap });
            },
            0 => {
                try c.dataLen(i, 52, "System CreateAccount");
                try c.count(i, 2, true);
                try c.expect(i, 0, "the funder", req.wallet, "the wallet");
                c.created += std.mem.readInt(u64, data[4..12], .little);
                if (c.created > req.rent_cap) return c.refuse(i, "new accounts get {d} lamports in all, more than the rent cap {d}", .{ c.created, req.rent_cap });
                const owner: Pubkey = .{ .bytes = data[20..52].* };
                const allowed = [_]Pubkey{ sol.token_program, sol.token_2022_program, sol.klend_program, sol.kvault_program };
                for (allowed) |a| {
                    if (a.eql(owner)) break;
                } else return c.refuse(i, "CreateAccount for program {f} ({s})", .{ owner, programName(owner) });
            },
            else => |t| return c.refuse(i, "System instruction {d} is not allowed", .{t}),
        }
    }
};

/// Checks `tx` (decoded) with `accounts` (its resolved account list,
/// `solana.resolveAccounts`) against `req`.
pub fn check(tx: sol.Transaction, accounts: []const sol.Account, req: Request) Verdict {
    var c: Checker = .{ .tx = tx, .accounts = accounts, .req = req };
    c.run() catch {};
    return c.verdict;
}

fn programName(p: Pubkey) []const u8 {
    const names = .{
        .{ sol.kfarms_program, "Kamino Farms" },   .{ sol.scope_program, "Scope" },
        .{ sol.memo_program, "Memo" },             .{ sol.memo_v1_program, "Memo v1" },
        .{ sol.memo_v4_program, "Memo v4" },       .{ sol.address_lookup_table_program, "Address Lookup Table" },
        .{ sol.klend_program, "Kamino Lending" },  .{ sol.kvault_program, "Kamino vaults" },
        .{ sol.token_program, "Token" },           .{ sol.token_2022_program, "Token-2022" },
        .{ sol.system_program, "System" },
    };
    inline for (names) |n| if (p.eql(n[0])) return n[1];
    return "unknown";
}

fn tokenName(tag: u8) []const u8 {
    return switch (tag) {
        3 => "Transfer",
        4 => "Approve",
        5 => "Revoke",
        6 => "SetAuthority",
        7 => "MintTo",
        8 => "Burn",
        12 => "TransferChecked",
        13 => "ApproveChecked",
        else => "instruction",
    };
}

// ---- tests ----

const testing = std.testing;

fn key(n: u8) Pubkey {
    var k: Pubkey = .{ .bytes = @splat(n) };
    k.bytes[0] = 0x50 ^ n;
    return k;
}

const T = struct {
    const wallet_kp_seed: [32]u8 = @splat(77);
    const market = key(1);
    const reserve = key(2);
    const mint = key(3);
    const vault = key(4);
    const obligation = key(5);
    const market_auth = key(6);
    const supply = key(7);
    const cmint = key(8);
    const dest_coll = key(9);
    const user_source = key(10);
    const obligation_farm = key(11);
    const reserve_farm = key(12);
    const user_metadata = key(13);
    const other = key(14);
    const table = key(15);
    const token_vault = key(16);
    const vault_auth = key(17);
    const shares_mint = key(18);
    const shares_ata = key(19);
    const event_auth = key(20);
    const global_config = key(21);
    const ctoken_vault = key(22);
    const other_market = key(23);
    const oracle = key(24);
    const lamports = 2_039_280;
};

fn wallet() Pubkey {
    return (sol.Keypair.fromSeed(T.wallet_kp_seed) catch unreachable).pubkey();
}

/// The wallet's associated token account for `mint` under Token.
fn ataOf(mint: Pubkey) Pubkey {
    return sol.associatedTokenAddress(wallet(), sol.token_program, mint);
}

fn ro(k: Pubkey) sol.AccountMeta {
    return .{ .key = k };
}

fn mw(k: Pubkey) sol.AccountMeta {
    return .{ .key = k, .writable = true };
}

fn signer(k: Pubkey) sol.AccountMeta {
    return .{ .key = k, .signer = true, .writable = true };
}

fn le(comptime N: usize, v: anytype) [N]u8 {
    var b: [N]u8 = undefined;
    std.mem.writeInt(@Int(.unsigned, N * 8), &b, v, .little);
    return b;
}

fn cat(a: std.mem.Allocator, parts: []const []const u8) []const u8 {
    return std.mem.concat(a, u8, parts) catch unreachable;
}

const B = struct {
    a: std.mem.Allocator,
    ixs: std.ArrayList(sol.BuildInstruction) = .empty,

    fn add(b: *B, program: Pubkey, metas: []const sol.AccountMeta, data: []const u8) void {
        b.ixs.append(b.a, .{ .program = program, .accounts = b.a.dupe(sol.AccountMeta, metas) catch unreachable, .data = b.a.dupe(u8, data) catch unreachable }) catch unreachable;
    }

    /// Instruction `i`'s account `pos` becomes `k`.
    fn set(b: *B, i: usize, pos: usize, k: Pubkey) void {
        const accs = @constCast(b.ixs.items[i].accounts);
        accs[pos].key = k;
    }

    fn budget(b: *B, price: u64) void {
        b.add(sol.compute_budget_program, &.{}, &([_]u8{2} ++ le(4, @as(u32, 400_000))));
        b.add(sol.compute_budget_program, &.{}, &([_]u8{3} ++ le(8, price)));
    }

    fn ataCreate(b: *B, mint: Pubkey) void {
        const w = wallet();
        b.add(sol.associated_token_program, &.{ signer(w), mw(sol.associatedTokenAddress(w, sol.token_program, mint)), ro(w), ro(mint), ro(sol.system_program), ro(sol.token_program) }, &.{1});
    }

    fn refreshReserve(b: *B, market: Pubkey) void {
        b.add(sol.klend_program, &.{ mw(T.reserve), ro(market), ro(sol.klend_program), ro(sol.klend_program), ro(sol.klend_program), ro(T.oracle) }, &sol.klend_ix.refresh_reserve);
    }

    fn klendMain(b: *B, disc: [8]u8, amount: u64, market: Pubkey, reserve: Pubkey, owner: Pubkey) void {
        b.add(sol.klend_program, &.{
            signer(owner),         mw(T.obligation),         ro(market),            ro(T.market_auth),
            mw(reserve),           ro(T.mint),                mw(T.supply),         mw(T.cmint),
            mw(T.dest_coll),       mw(ataOf(T.mint)),        ro(sol.klend_program), ro(sol.token_program),
            ro(sol.token_program),  ro(sol.sysvar_instructions), mw(T.obligation_farm), mw(T.reserve_farm),
            ro(sol.kfarms_program),
        }, &(disc ++ le(8, amount)));
    }

    fn kvaultDeposit(b: *B, amount: u64, vault: Pubkey) void {
        const w = wallet();
        b.add(sol.kvault_program, &.{
            signer(w),               mw(vault),               mw(T.token_vault), ro(sol.native_mint),
            ro(T.vault_auth),         mw(T.shares_mint),       mw(T.user_source), mw(ataOf(T.shares_mint)),
            ro(sol.klend_program),    ro(sol.token_program),    ro(sol.token_program), ro(T.event_auth),
            ro(sol.kvault_program),   mw(T.reserve),           ro(T.market),
        }, &(sol.kvault_ix.deposit ++ le(8, amount)));
    }

    fn kvaultWithdraw(b: *B, shares: u64, vault: Pubkey) void {
        const w = wallet();
        b.add(sol.kvault_program, &.{
            signer(w),            mw(vault),              ro(T.global_config),     mw(T.token_vault),
            ro(T.vault_auth),      mw(ataOf(T.mint)),      mw(T.mint),             mw(ataOf(T.shares_mint)),
            mw(T.shares_mint),    ro(sol.token_program),   ro(sol.token_program),   ro(sol.klend_program),
            ro(T.event_auth),      ro(sol.kvault_program),  mw(vault),              mw(T.reserve),
            mw(T.ctoken_vault),   ro(T.market),            ro(T.market_auth),       mw(T.supply),
            mw(T.cmint),          ro(sol.token_program),   ro(sol.sysvar_instructions), ro(T.event_auth),
            ro(sol.kvault_program),
        }, &(sol.kvault_ix.withdraw ++ le(8, shares)));
    }

    /// Compiles (v0, with a lookup table holding some accounts), encodes,
    /// decodes, resolves and checks.
    fn verdict(b: *B, req: Request) !Verdict {
        const table_addrs = [_]Pubkey{ T.market_auth, T.supply, T.cmint, T.reserve_farm, T.event_auth, T.global_config, sol.sysvar_instructions };
        const msg = try sol.compileMessage(b.a, .v0, wallet(), b.ixs.items, @splat(3), .{ .key = T.table, .addresses = &table_addrs });
        const sigs = try b.a.alloc([64]u8, msg.header.num_required_signatures);
        for (sigs) |*sg| sg.* = @splat(0);
        const raw = try sol.encodeTransaction(b.a, sigs, msg);
        const tx = try sol.decodeTransaction(b.a, raw);
        const tdata = try sol.encodeLookupTable(b.a, null, &table_addrs);
        const accts = try sol.resolveAccounts(b.a, tx.message, &.{.{ .key = T.table, .table = try sol.parseLookupTable(tdata) }});
        return check(tx, accts, req);
    }
};

fn klendDepositRequest() Request {
    return .{ .kind = .klend_deposit, .wallet = wallet(), .market = T.market, .reserve = T.reserve, .mint = T.mint, .amount = 1_000_000, .max_cu_price = 50_000, .rent_cap = 10_000_000 };
}

/// The wallet's own lookup table at `slot`: CreateLookupTable's data and the table.
fn lutCreate(slot: u64) struct { data: [13]u8, table: Pubkey } {
    const w = wallet();
    const slot_le = le(8, slot);
    const f = sol.findProgramAddress(&.{ &w.bytes, &slot_le }, sol.address_lookup_table_program) catch unreachable;
    return .{ .data = le(4, @as(u32, 0)) ++ slot_le ++ [_]u8{f.bump}, .table = f.key };
}

/// The shape Kamino's API gave for a first deposit (live probe,
/// 2026-12-17), plus a batch refresh and a farm refresh.
fn wellFormedKlendDeposit(b: *B) void {
    const w = wallet();
    b.budget(1_000);
    b.ataCreate(T.mint);
    const lut = lutCreate(380_000_000);
    b.add(sol.address_lookup_table_program, &.{ mw(lut.table), signer(w), signer(w), ro(sol.system_program) }, &lut.data);
    b.add(sol.klend_program, &.{ signer(w), signer(w), mw(T.user_metadata), ro(sol.klend_program), ro(sol.sysvar_rent), ro(sol.system_program) }, &(sol.klend_ix.init_user_metadata ++ @as([32]u8, @splat(0))));
    b.add(sol.klend_program, &.{ signer(w), signer(w), mw(T.obligation), ro(T.market), ro(sol.system_program), ro(sol.system_program), ro(T.user_metadata), ro(sol.sysvar_rent), ro(sol.system_program) }, &(sol.klend_ix.init_obligation ++ [_]u8{ 0, 0 }));
    b.add(sol.klend_program, &.{ signer(w), ro(w), mw(T.obligation), ro(T.market_auth), mw(T.reserve), mw(T.reserve_farm), mw(T.obligation_farm), ro(T.market), ro(sol.kfarms_program), ro(sol.sysvar_rent), ro(sol.system_program) }, &(sol.klend_ix.init_obligation_farms_for_reserve ++ [_]u8{0}));
    b.refreshReserve(T.market);
    b.add(sol.klend_program, &.{ ro(T.market), mw(T.obligation) }, &sol.klend_ix.refresh_obligation);
    b.add(sol.klend_program, &.{ mw(T.reserve), ro(T.market) }, &(sol.klend_ix.refresh_reserves_batch ++ [_]u8{1}));
    b.klendMain(sol.klend_ix.deposit_v2, 1_000_000, T.market, T.reserve, w);
    b.add(sol.klend_program, &.{ signer(w), ro(T.obligation), ro(T.market_auth), ro(T.reserve), mw(T.reserve_farm), mw(T.obligation_farm), ro(T.market), ro(sol.kfarms_program), ro(sol.sysvar_rent), ro(sol.system_program) }, &(sol.klend_ix.refresh_obligation_farms_for_reserve ++ [_]u8{0}));
}

fn expectRefused(v: Verdict, ix: ?usize, needle: []const u8) !void {
    if (v.ok or !std.mem.containsAtLeast(u8, v.text(), 1, needle) or !std.meta.eql(ix, v.instruction)) {
        std.debug.print("verdict: ok={} ix={?d} \"{s}\" (wanted \"{s}\" at {?d})\n", .{ v.ok, v.instruction, v.text(), needle, ix });
        return error.TestUnexpectedResult;
    }
}

fn expectOk(v: Verdict) !void {
    if (!v.ok) {
        std.debug.print("refused: {s}\n", .{v.text()});
        return error.TestUnexpectedResult;
    }
}

test "a_well_formed_klend_deposit_passes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: B = .{ .a = arena.allocator() };
    wellFormedKlendDeposit(&b);
    const v = try b.verdict(klendDepositRequest());
    try expectOk(v);
    try testing.expect(std.mem.startsWith(u8, v.text(), "klend deposit of 1000000 base units of the token"));
}

test "a_well_formed_klend_withdraw_passes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: B = .{ .a = arena.allocator() };
    const w = wallet();
    b.budget(1_000);
    b.ataCreate(T.mint);
    b.refreshReserve(T.market);
    b.add(sol.klend_program, &.{ ro(T.market), mw(T.obligation), ro(T.reserve) }, &sol.klend_ix.refresh_obligation);
    b.klendMain(sol.klend_ix.withdraw_v2, 999_999_999, T.market, T.reserve, w);
    b.add(sol.token_program, &.{ mw(T.user_source), mw(w), signer(w) }, &.{9});
    var req = klendDepositRequest();
    req.kind = .klend_withdraw;
    try expectOk(try b.verdict(req));
}

fn kvaultRequest(kind: Kind) Request {
    return .{ .kind = kind, .wallet = wallet(), .vault = T.vault, .shares_mint = T.shares_mint, .mint = sol.native_mint, .amount = 500_000_000, .max_cu_price = 50_000, .rent_cap = 10_000_000 };
}

/// A kvault deposit of SOL: wrap, deposit, close the wrapped account.
fn wellFormedKvaultDeposit(b: *B) void {
    const w = wallet();
    const wsol = sol.associatedTokenAddress(w, sol.token_program, sol.native_mint);
    b.budget(2_000);
    b.ataCreate(sol.native_mint);
    b.add(sol.system_program, &.{ signer(w), mw(wsol) }, &(le(4, @as(u32, 2)) ++ le(8, @as(u64, 500_000_000))));
    b.add(sol.token_program, &.{mw(wsol)}, &.{17});
    b.refreshReserve(T.other_market); // a vault's reserve in another market
    b.kvaultDeposit(500_000_000, T.vault);
    b.add(sol.token_program, &.{ mw(wsol), mw(w), signer(w) }, &.{9});
}

test "a_well_formed_kvault_deposit_passes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: B = .{ .a = arena.allocator() };
    wellFormedKvaultDeposit(&b);
    try expectOk(try b.verdict(kvaultRequest(.kvault_deposit)));
}

test "a_well_formed_kvault_withdraw_passes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]bool{ true, false }) |full| {
        var b: B = .{ .a = arena.allocator() };
        b.budget(2_000);
        b.ataCreate(sol.native_mint);
        if (full) b.kvaultWithdraw(std.math.maxInt(u64), T.vault) else {
            const w = wallet();
            b.add(sol.kvault_program, &.{
                signer(w),         mw(T.vault),            ro(T.global_config),   mw(T.token_vault),
                ro(T.vault_auth),   mw(ataOf(T.mint)),      mw(T.mint),           mw(ataOf(T.shares_mint)),
                mw(T.shares_mint), ro(sol.token_program),   ro(sol.token_program), ro(sol.klend_program),
                ro(T.event_auth),   ro(sol.kvault_program),
            }, &(sol.kvault_ix.withdraw_from_available ++ le(8, @as(u64, 5))));
        }
        var req = kvaultRequest(.kvault_withdraw);
        req.mint = T.mint;
        // all shares (u64 max), or 5 of them
        req.amount = if (full) std.math.maxInt(u64) else 5;
        try expectOk(try b.verdict(req));
        try testing.expect(std.mem.indexOf(u8, (try b.verdict(req)).text(), " shares ") != null);
        // more shares than asked
        req.amount = if (full) 1_000 else 4;
        try expectRefused(try b.verdict(req), 3, "more than the");
        // another vault's shares mint
        req.amount = std.math.maxInt(u64);
        req.shares_mint = T.other;
        try expectRefused(try b.verdict(req), 3, "the shares mint is");
    }
}

test "a_kvault_deposit_with_another_shares_mint_is_refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: B = .{ .a = arena.allocator() };
    b.kvaultDeposit(1, T.vault);
    var req = kvaultRequest(.kvault_deposit);
    req.shares_mint = T.other;
    try expectRefused(try b.verdict(req), 0, "the shares mint is");
}

test "a_withdraw_may_not_transfer_sol_beyond_the_rent_cap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const w = wallet();
    const wsol = sol.associatedTokenAddress(w, sol.token_program, sol.native_mint);
    var b: B = .{ .a = arena.allocator() };
    b.kvaultWithdraw(5, T.vault);
    b.add(sol.system_program, &.{ signer(w), mw(wsol) }, &(le(4, @as(u32, 2)) ++ le(8, @as(u64, 10_000_001))));
    var req = kvaultRequest(.kvault_withdraw);
    req.mint = T.mint;
    try expectRefused(try b.verdict(req), 1, "more than the 0 asked plus the rent cap 10000000");
}

/// Builds the well-formed klend deposit, lets `edit` change it, and checks.
fn klendVariant(edit: *const fn (*B) void, req: Request) !Verdict {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: B = .{ .a = arena.allocator() };
    wellFormedKlendDeposit(&b);
    edit(&b);
    return b.verdict(req);
}

test "a_second_signer_or_another_fee_payer_is_refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        var b: B = .{ .a = a };
        wellFormedKlendDeposit(&b);
        b.add(sol.system_program, &.{ signer(T.other), mw(T.other) }, &(le(4, @as(u32, 2)) ++ le(8, @as(u64, 1))));
        try expectRefused(try b.verdict(klendDepositRequest()), null, "signatures are required");
    }
    {
        // a deposit built with another payer
        var b: B = .{ .a = a };
        b.budget(1);
        b.klendMain(sol.klend_ix.deposit_v2, 1, T.market, T.reserve, wallet());
        const msg = try sol.compileMessage(a, .v0, T.other, b.ixs.items, @splat(3), null);
        const raw = try sol.encodeTransaction(a, &.{ @as([64]u8, @splat(0)), @as([64]u8, @splat(0)) }, msg);
        const tx = try sol.decodeTransaction(a, raw);
        const accts = try sol.resolveAccounts(a, tx.message, &.{});
        try expectRefused(check(tx, accts, klendDepositRequest()), null, "signatures are required");
        // one signer, but not the wallet
        var req = klendDepositRequest();
        req.wallet = T.other;
        var b2: B = .{ .a = a };
        b2.budget(1);
        b2.klendMain(sol.klend_ix.deposit_v2, 1, T.market, T.reserve, wallet());
        const msg2 = try sol.compileMessage(a, .v0, wallet(), b2.ixs.items, @splat(3), null);
        const tx2 = try sol.decodeTransaction(a, try sol.encodeTransaction(a, &.{@as([64]u8, @splat(0))}, msg2));
        try expectRefused(check(tx2, try sol.resolveAccounts(a, tx2.message, &.{}), req), null, "the fee payer is");
    }
    {
        // resolved accounts that do not belong to the message
        var b: B = .{ .a = a };
        b.budget(1);
        b.klendMain(sol.klend_ix.deposit_v2, 1, T.market, T.reserve, wallet());
        const msg = try sol.compileMessage(a, .v0, wallet(), b.ixs.items, @splat(3), null);
        const tx = try sol.decodeTransaction(a, try sol.encodeTransaction(a, &.{@as([64]u8, @splat(0))}, msg));
        const accts = try sol.resolveAccounts(a, tx.message, &.{});
        try expectRefused(check(tx, accts[0 .. accts.len - 1], klendDepositRequest()), null, "do not match");
    }
}

test "programs_not_on_the_list_refuse_the_transaction" {
    const cases = comptime .{
        .{ sol.memo_program, "Memo" },
        .{ sol.kfarms_program, "Kamino Farms" },
        .{ key(99), "unknown" },
        .{ sol.address_lookup_table_program, "Address Lookup Table" },
    };
    inline for (cases) |c| {
        const edit = struct {
            fn f(b: *B) void {
                b.add(c[0], &.{mw(T.obligation_farm)}, "hello");
            }
        }.f;
        try expectRefused(try klendVariant(&edit, klendDepositRequest()), 12, c[1]);
    }
}

test "klend_instructions_off_the_list_or_on_another_market_are_refused" {
    const Case = struct { edit: *const fn (*B) void, ix: ?usize, needle: []const u8 };
    const cases = [_]Case{
        // borrow_obligation_liquidity_v2
        .{ .edit = struct {
            fn f(b: *B) void {
                b.klendMain(sol.anchorDiscriminator("borrow_obligation_liquidity_v2"), 1, T.market, T.reserve, wallet());
            }
        }.f, .ix = 12, .needle = "is not allowed" },
        // a second deposit
        .{ .edit = struct {
            fn f(b: *B) void {
                b.klendMain(sol.klend_ix.deposit_v2, 1, T.market, T.reserve, wallet());
            }
        }.f, .ix = 12, .needle = "a second deposit" },
        // a withdraw in a deposit request
        .{ .edit = struct {
            fn f(b: *B) void {
                b.klendMain(sol.klend_ix.withdraw_v2, 1, T.market, T.reserve, wallet());
            }
        }.f, .ix = 12, .needle = "a klend withdraw in a klend deposit request" },
        // a refresh on another market
        .{ .edit = struct {
            fn f(b: *B) void {
                b.refreshReserve(T.other_market);
            }
        }.f, .ix = 12, .needle = "the lending market is" },
        .{ .edit = struct {
            fn f(b: *B) void {
                b.add(sol.klend_program, &.{ ro(T.other_market), mw(T.obligation) }, &sol.klend_ix.refresh_obligation);
            }
        }.f, .ix = 12, .needle = "the lending market is" },
        .{ .edit = struct {
            fn f(b: *B) void {
                b.add(sol.klend_program, &.{ mw(T.reserve), ro(T.market), mw(T.reserve), ro(T.other_market) }, &(sol.klend_ix.refresh_reserves_batch ++ [_]u8{1}));
            }
        }.f, .ix = 12, .needle = "a lending market is" },
        .{ .edit = struct {
            fn f(b: *B) void {
                b.add(sol.klend_program, &.{ mw(T.reserve), ro(T.market), mw(T.reserve) }, &(sol.klend_ix.refresh_reserves_batch ++ [_]u8{1}));
            }
        }.f, .ix = 12, .needle = "not groups of 2" },
        // too short data
        .{ .edit = struct {
            fn f(b: *B) void {
                b.add(sol.klend_program, &.{}, &.{ 1, 2, 3 });
            }
        }.f, .ix = 12, .needle = "3 bytes of data" },
    };
    for (cases) |c| try expectRefused(try klendVariant(c.edit, klendDepositRequest()), c.ix, c.needle);
}

test "a_klend_deposit_on_another_market_reserve_mint_owner_or_amount_is_refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const w = wallet();
    const Case = struct { market: Pubkey, reserve: Pubkey, owner: Pubkey, amount: u64, needle: []const u8, kind: Kind = .klend_deposit };
    const cases = [_]Case{
        .{ .market = T.other_market, .reserve = T.reserve, .owner = w, .amount = 1, .needle = "the lending market is" },
        .{ .market = T.market, .reserve = T.other, .owner = w, .amount = 1, .needle = "the reserve is" },
        .{ .market = T.market, .reserve = T.reserve, .owner = T.other, .amount = 1, .needle = "signatures are required" },
        .{ .market = T.market, .reserve = T.reserve, .owner = w, .amount = 1_000_001, .needle = "more than the 1000000 asked" },
        .{ .market = T.market, .reserve = T.reserve, .owner = w, .amount = 1, .needle = "there is no klend withdraw", .kind = .klend_withdraw },
    };
    for (cases) |c| {
        var b: B = .{ .a = arena.allocator() };
        b.budget(1);
        b.klendMain(sol.klend_ix.deposit_v2, c.amount, c.market, c.reserve, c.owner);
        var req = klendDepositRequest();
        if (c.kind == .klend_withdraw) {
            // the deposit is refused first: it is not the kind asked
            req.kind = .klend_withdraw;
            try expectRefused(try b.verdict(req), 2, "a klend deposit in a klend withdraw request");
            var b2: B = .{ .a = arena.allocator() };
            b2.budget(1);
            try expectRefused(try b2.verdict(req), null, c.needle);
            continue;
        }
        const v = try b.verdict(req);
        try expectRefused(v, if (c.owner.eql(w)) 2 else null, c.needle);
    }
    // another mint
    var b: B = .{ .a = arena.allocator() };
    b.klendMain(sol.klend_ix.deposit_v2, 1, T.market, T.reserve, w);
    var req = klendDepositRequest();
    req.mint = T.other;
    try expectRefused(try b.verdict(req), 0, "liquidity mint is");
    // an account list of the wrong length
    var b3: B = .{ .a = arena.allocator() };
    b3.add(sol.klend_program, &.{signer(w)}, &(sol.klend_ix.deposit_v2 ++ le(8, @as(u64, 1))));
    try expectRefused(try b3.verdict(klendDepositRequest()), 0, "1 accounts where 17 are expected");
}

test "kvault_instructions_on_another_vault_or_of_the_wrong_kind_are_refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        var b: B = .{ .a = a };
        b.kvaultDeposit(1, T.other);
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 0, "the vault is");
    }
    {
        var b: B = .{ .a = a };
        b.kvaultWithdraw(1, T.vault);
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 0, "a kvault withdraw in a kvault deposit request");
    }
    {
        var b: B = .{ .a = a };
        b.kvaultDeposit(1, T.vault);
        b.kvaultDeposit(1, T.vault);
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 1, "a second deposit");
    }
    {
        var b: B = .{ .a = a };
        b.kvaultDeposit(500_000_001, T.vault);
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 0, "more than the 500000000 asked");
    }
    {
        var b: B = .{ .a = a };
        b.kvaultDeposit(1, T.vault);
        var req = kvaultRequest(.kvault_deposit);
        req.mint = T.other;
        try expectRefused(try b.verdict(req), 0, "the token mint is");
    }
    {
        // a vault instruction not on the list (invest)
        var b: B = .{ .a = a };
        b.add(sol.kvault_program, &.{signer(wallet())}, &sol.anchorDiscriminator("invest"));
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 0, "is not allowed");
    }
    {
        // klend's deposit in a kvault request, and init_obligation there
        var b: B = .{ .a = a };
        b.klendMain(sol.klend_ix.deposit_v2, 1, T.market, T.reserve, wallet());
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 0, "a klend deposit in a kvault deposit request");
        var b2: B = .{ .a = a };
        b2.add(sol.klend_program, &.{ ro(T.market), mw(T.obligation) }, &sol.klend_ix.refresh_obligation);
        try expectRefused(try b2.verdict(kvaultRequest(.kvault_deposit)), 0, "in a kvault deposit request");
    }
}

test "compute_budget_beyond_the_limit_or_off_the_list_is_refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        var b: B = .{ .a = a };
        b.budget(50_001);
        b.kvaultDeposit(1, T.vault);
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 1, "above the limit 50000");
    }
    {
        var b: B = .{ .a = a };
        b.add(sol.compute_budget_program, &.{}, &([_]u8{1} ++ le(4, @as(u32, 256 * 1024)))); // RequestHeapFrame
        b.kvaultDeposit(1, T.vault);
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 0, "Compute Budget instruction 1");
    }
    {
        var b: B = .{ .a = a };
        b.budget(1);
        b.budget(1);
        b.kvaultDeposit(1, T.vault);
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 2, "a second SetComputeUnitLimit");
    }
    {
        var b: B = .{ .a = a };
        b.add(sol.compute_budget_program, &.{}, &.{ 3, 1, 2 });
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 0, "SetComputeUnitPrice with 3 bytes");
    }
}

test "token_instructions_that_could_move_or_give_away_tokens_are_refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = wallet();
    const Case = struct { prog: Pubkey, metas: []const sol.AccountMeta, data: []const u8, needle: []const u8 };
    const cases = [_]Case{
        .{ .prog = sol.token_program, .metas = &.{ mw(T.user_source), mw(T.other), signer(w) }, .data = &([_]u8{3} ++ le(8, @as(u64, 5))), .needle = "Token Transfer (3)" },
        .{ .prog = sol.token_2022_program, .metas = &.{ mw(T.user_source), ro(T.mint), mw(T.other), signer(w) }, .data = &([_]u8{12} ++ le(8, @as(u64, 5)) ++ [_]u8{6}), .needle = "Token-2022 TransferChecked (12)" },
        .{ .prog = sol.token_program, .metas = &.{ mw(T.user_source), ro(T.other), signer(w) }, .data = &([_]u8{4} ++ le(8, @as(u64, 5))), .needle = "Approve (4)" },
        .{ .prog = sol.token_program, .metas = &.{ mw(T.user_source), signer(w) }, .data = &([_]u8{ 6, 2, 1 } ++ T.other.bytes), .needle = "SetAuthority (6)" },
        .{ .prog = sol.token_program, .metas = &.{ mw(T.user_source), mw(T.other), signer(w) }, .data = &.{9}, .needle = "CloseAccount's destination is" },
        .{ .prog = sol.token_program, .metas = &.{ mw(T.user_source), mw(w), ro(T.other) }, .data = &.{9}, .needle = "CloseAccount's authority is" },
        .{ .prog = sol.token_program, .metas = &.{ mw(T.user_source), ro(T.mint) }, .data = &([_]u8{18} ++ T.other.bytes), .needle = "InitializeAccount3 for owner" },
        .{ .prog = sol.token_program, .metas = &.{mw(T.user_source)}, .data = &.{ 17, 0 }, .needle = "SyncNative with 2 bytes" },
    };
    for (cases) |c| {
        var b: B = .{ .a = a };
        b.kvaultDeposit(1, T.vault);
        b.add(c.prog, c.metas, c.data);
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 1, c.needle);
    }
    // InitializeAccount3 for the wallet is fine
    var b: B = .{ .a = a };
    b.kvaultDeposit(1, T.vault);
    b.add(sol.token_program, &.{ mw(T.user_source), ro(T.mint) }, &([_]u8{18} ++ w.bytes));
    try expectOk(try b.verdict(kvaultRequest(.kvault_deposit)));
}

test "associated_token_account_instructions_for_someone_else_are_refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = wallet();
    const Case = struct { metas: []const sol.AccountMeta, data: []const u8, needle: []const u8 };
    const cases = [_]Case{
        .{ .metas = &.{ signer(w), mw(T.other), ro(T.other), ro(T.mint), ro(sol.system_program), ro(sol.token_program) }, .data = &.{1}, .needle = "the new account's owner is" },
        .{ .metas = &.{ mw(T.other), mw(T.shares_ata), ro(w), ro(T.mint), ro(sol.system_program), ro(sol.token_program) }, .data = &.{}, .needle = "the payer is" },
        .{ .metas = &.{ signer(w), mw(T.other), ro(T.other), ro(T.mint), ro(sol.system_program), ro(sol.token_program) }, .data = &.{2}, .needle = "instruction 2 is not allowed" },
        .{ .metas = &.{ signer(w), mw(T.other) }, .data = &.{0}, .needle = "at least 6" },
    };
    for (cases) |c| {
        var b: B = .{ .a = a };
        b.kvaultDeposit(1, T.vault);
        b.add(sol.associated_token_program, c.metas, c.data);
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 1, c.needle);
    }
}

test "system_transfers_and_new_accounts_beyond_the_rules_are_refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = wallet();
    const wsol = sol.associatedTokenAddress(w, sol.token_program, sol.native_mint);
    const transfer = le(4, @as(u32, 2));
    const create = le(4, @as(u32, 0));
    const Case = struct { metas: []const sol.AccountMeta, data: []const u8, needle: []const u8 };
    const cases = [_]Case{
        .{ .metas = &.{ signer(w), mw(T.other) }, .data = &(transfer ++ le(8, @as(u64, 1))), .needle = "the recipient is" },
        .{ .metas = &.{ signer(w), mw(wsol) }, .data = &(transfer ++ le(8, @as(u64, 510_000_001))), .needle = "more than the 500000000 asked plus the rent cap 10000000" },
        .{ .metas = &.{ signer(w), signer(T.other) }, .data = &(create ++ le(8, @as(u64, 1)) ++ le(8, @as(u64, 165)) ++ sol.token_program.bytes), .needle = "signatures are required" },
        .{ .metas = &.{ signer(w), mw(T.other) }, .data = &(create ++ le(8, @as(u64, 10_000_001)) ++ le(8, @as(u64, 165)) ++ sol.token_program.bytes), .needle = "more than the rent cap" },
        .{ .metas = &.{ signer(w), mw(T.other) }, .data = &(create ++ le(8, @as(u64, 1)) ++ le(8, @as(u64, 165)) ++ sol.memo_program.bytes), .needle = "CreateAccount for program" },
        .{ .metas = &.{signer(w)}, .data = &(le(4, @as(u32, 1)) ++ sol.kfarms_program.bytes), .needle = "System instruction 1 is not allowed" },
        .{ .metas = &.{ signer(w), mw(wsol) }, .data = &(transfer ++ le(4, @as(u32, 1))), .needle = "System Transfer with 8 bytes" },
    };
    for (cases) |c| {
        var b: B = .{ .a = a };
        b.kvaultDeposit(1, T.vault);
        b.add(sol.system_program, c.metas, c.data);
        const v = try b.verdict(kvaultRequest(.kvault_deposit));
        try expectRefused(v, if (std.mem.eql(u8, c.needle, "signatures are required")) null else 1, c.needle);
    }
    // two transfers that each fit but together do not
    var b: B = .{ .a = a };
    b.kvaultDeposit(1, T.vault);
    b.add(sol.system_program, &.{ signer(w), mw(wsol) }, &(transfer ++ le(8, @as(u64, 300_000_000))));
    b.add(sol.system_program, &.{ signer(w), mw(wsol) }, &(transfer ++ le(8, @as(u64, 300_000_000))));
    try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 2, "transfers 600000000 lamports in all");
    // a new account owned by Token within the cap is fine
    var b2: B = .{ .a = a };
    b2.kvaultDeposit(1, T.vault);
    b2.add(sol.system_program, &.{ signer(w), mw(T.other) }, &(create ++ le(8, @as(u64, T.lamports)) ++ le(8, @as(u64, 165)) ++ sol.token_program.bytes));
    try expectOk(try b2.verdict(kvaultRequest(.kvault_deposit)));
}

test "a_transaction_without_the_requested_move_is_refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: B = .{ .a = arena.allocator() };
    b.budget(1);
    b.refreshReserve(T.market);
    try expectRefused(try b.verdict(klendDepositRequest()), null, "there is no klend deposit instruction");
}

test "the_wallets_own_lookup_table_may_be_made_and_extended_but_nothing_else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = wallet();
    const lut = lutCreate(380_000_000);
    const extend2 = le(4, @as(u32, 2)) ++ le(8, @as(u64, 2)) ++ T.other.bytes ++ T.market.bytes;
    const Case = struct { metas: []const sol.AccountMeta, data: []const u8, needle: ?[]const u8 };
    const cases = [_]Case{
        // extend, with and without a payer
        .{ .metas = &.{ mw(lut.table), signer(w), signer(w), ro(sol.system_program) }, .data = &extend2, .needle = null },
        .{ .metas = &.{ mw(lut.table), signer(w) }, .data = &extend2, .needle = null },
        // another authority
        .{ .metas = &.{ mw(lut.table), ro(T.other), signer(w), ro(sol.system_program) }, .data = &lut.data, .needle = "the table's authority is" },
        // another payer (not a signer, so only the position can catch it)
        .{ .metas = &.{ mw(lut.table), signer(w), mw(T.other), ro(sol.system_program) }, .data = &lut.data, .needle = "the payer is" },
        // a table that is not the wallet's at that slot and bump
        .{ .metas = &.{ mw(T.other), signer(w), signer(w), ro(sol.system_program) }, .data = &lut.data, .needle = "the table is" },
        // Freeze (1), Deactivate (3), Close (4)
        .{ .metas = &.{ mw(lut.table), signer(w) }, .data = &le(4, @as(u32, 1)), .needle = "instruction 1 is not allowed" },
        .{ .metas = &.{ mw(lut.table), signer(w) }, .data = &le(4, @as(u32, 3)), .needle = "instruction 3 is not allowed" },
        .{ .metas = &.{ mw(lut.table), signer(w), mw(w) }, .data = &le(4, @as(u32, 4)), .needle = "instruction 4 is not allowed" },
        // a count that does not fit the data
        .{ .metas = &.{ mw(lut.table), signer(w) }, .data = &(le(4, @as(u32, 2)) ++ le(8, @as(u64, 3)) ++ T.other.bytes), .needle = "for 3 addresses" },
    };
    for (cases) |c| {
        var b: B = .{ .a = a };
        b.kvaultDeposit(1, T.vault);
        b.add(sol.address_lookup_table_program, c.metas, c.data);
        const v = try b.verdict(kvaultRequest(.kvault_deposit));
        if (c.needle) |n| try expectRefused(v, 1, n) else try expectOk(v);
    }
    // the table's rent counts under the rent cap
    var b: B = .{ .a = a };
    b.kvaultDeposit(1, T.vault);
    b.add(sol.address_lookup_table_program, &.{ mw(lut.table), signer(w), signer(w), ro(sol.system_program) }, &lut.data);
    var req = kvaultRequest(.kvault_deposit);
    req.rent_cap = 6_960 * (128 + 56) - 1;
    try expectRefused(try b.verdict(req), 1, "more than the rent cap");
    req.rent_cap += 1;
    try expectOk(try b.verdict(req));
}

test "the_wallet_may_appear_only_where_an_instruction_names_it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = wallet();
    {
        // a kvault deposit with many remaining accounts (Kamino sent 27) is fine ...
        var b: B = .{ .a = a };
        var metas: std.ArrayList(sol.AccountMeta) = .empty;
        try metas.appendSlice(a, &.{
            signer(w),             mw(T.vault),           mw(T.token_vault),     ro(sol.native_mint),
            ro(T.vault_auth),      mw(T.shares_mint),     mw(T.user_source),     mw(ataOf(T.shares_mint)),
            ro(sol.klend_program), ro(sol.token_program), ro(sol.token_program), ro(T.event_auth),
            ro(sol.kvault_program),
        });
        for (0..14) |k| try metas.append(a, if (k % 2 == 0) mw(key(@intCast(100 + k))) else ro(key(@intCast(100 + k))));
        b.add(sol.kvault_program, metas.items, &(sol.kvault_ix.deposit ++ le(8, @as(u64, 1))));
        try expectOk(try b.verdict(kvaultRequest(.kvault_deposit)));
        // ... but not with the wallet among them
        try metas.append(a, mw(w));
        var b2: B = .{ .a = a };
        b2.add(sol.kvault_program, metas.items, &(sol.kvault_ix.deposit ++ le(8, @as(u64, 1))));
        try expectRefused(try b2.verdict(kvaultRequest(.kvault_deposit)), 0, "the wallet is passed as account 27");
    }
    {
        // a refresh that passes the wallet as an oracle
        var b: B = .{ .a = a };
        b.kvaultDeposit(1, T.vault);
        b.add(sol.klend_program, &.{ mw(T.reserve), ro(T.market), ro(w), ro(sol.klend_program), ro(sol.klend_program), ro(T.oracle) }, &sol.klend_ix.refresh_reserve);
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 1, "the wallet is passed as account 2");
    }
    {
        // SyncNative on the wallet itself
        var b: B = .{ .a = a };
        b.kvaultDeposit(1, T.vault);
        b.add(sol.token_program, &.{mw(w)}, &.{17});
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 1, "the wallet is passed as account 0");
    }
}

test "money_comes_back_only_to_the_wallets_own_token_accounts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w = wallet();
    var wreq = klendDepositRequest();
    wreq.kind = .klend_withdraw;
    {
        // klend withdraw: userDestinationLiquidity (9)
        var b: B = .{ .a = a };
        b.klendMain(sol.klend_ix.withdraw_v2, 5, T.market, T.reserve, w);
        try expectOk(try b.verdict(wreq));
        b.set(0, 9, T.other);
        try expectRefused(try b.verdict(wreq), 0, "the destination of the token is");
    }
    {
        // the same under Token-2022: the account is derived with the program at 12
        var b: B = .{ .a = a };
        b.klendMain(sol.klend_ix.withdraw_v2, 5, T.market, T.reserve, w);
        b.set(0, 12, sol.token_2022_program);
        try expectRefused(try b.verdict(wreq), 0, "the destination of the token is");
        b.set(0, 9, sol.associatedTokenAddress(w, sol.token_2022_program, T.mint));
        try expectOk(try b.verdict(wreq));
    }
    var vreq = kvaultRequest(.kvault_withdraw);
    vreq.mint = T.mint;
    vreq.amount = 5;
    for ([_]struct { pos: usize, needle: []const u8 }{
        .{ .pos = 5, .needle = "the destination of the token is" },
        .{ .pos = 7, .needle = "the wallet's shares account is" },
    }) |c| {
        // kvault withdraw: userTokenAta (5), userSharesAta (7)
        var b: B = .{ .a = a };
        b.kvaultWithdraw(5, T.vault);
        try expectOk(try b.verdict(vreq));
        b.set(0, c.pos, T.other);
        try expectRefused(try b.verdict(vreq), 0, c.needle);
    }
    {
        // kvault deposit: userSharesAta (7)
        var b: B = .{ .a = a };
        b.kvaultDeposit(1, T.vault);
        b.set(0, 7, T.other);
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), 0, "the wallet's shares account is");
    }
}

test "kamino_instructions_name_the_real_programs_and_sysvars" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // the well-formed deposit: 2 the token account, 4 init_user_metadata,
    // 5 init_obligation, 6 init_obligation_farms_for_reserve, 10 the
    // deposit, 11 refresh_obligation_farms_for_reserve
    const Case = struct { ix: usize, pos: usize, needle: []const u8 };
    const cases = [_]Case{
        .{ .ix = 2, .pos = 4, .needle = "the System program is" },
        .{ .ix = 2, .pos = 5, .needle = "not Token or Token-2022" },
        .{ .ix = 4, .pos = 4, .needle = "the rent sysvar is" },
        .{ .ix = 4, .pos = 5, .needle = "the System program is" },
        .{ .ix = 5, .pos = 7, .needle = "the rent sysvar is" },
        .{ .ix = 5, .pos = 8, .needle = "the System program is" },
        .{ .ix = 6, .pos = 8, .needle = "the farms program is" },
        .{ .ix = 6, .pos = 9, .needle = "the rent sysvar is" },
        .{ .ix = 6, .pos = 10, .needle = "the System program is" },
        .{ .ix = 10, .pos = 11, .needle = "not Token or Token-2022" },
        .{ .ix = 10, .pos = 12, .needle = "not Token or Token-2022" },
        .{ .ix = 10, .pos = 13, .needle = "the instructions sysvar is" },
        .{ .ix = 10, .pos = 16, .needle = "the farms program is" },
        .{ .ix = 11, .pos = 7, .needle = "the farms program is" },
        .{ .ix = 11, .pos = 8, .needle = "the rent sysvar is" },
        .{ .ix = 11, .pos = 9, .needle = "the System program is" },
    };
    for (cases) |c| {
        var b: B = .{ .a = a };
        wellFormedKlendDeposit(&b);
        b.set(c.ix, c.pos, T.other);
        try expectRefused(try b.verdict(klendDepositRequest()), c.ix, c.needle);
    }
    for ([_]Case{
        .{ .ix = 0, .pos = 8, .needle = "the Kamino Lending program is" },
        .{ .ix = 0, .pos = 9, .needle = "not Token or Token-2022" },
        .{ .ix = 0, .pos = 10, .needle = "not Token or Token-2022" },
        .{ .ix = 0, .pos = 12, .needle = "the Kamino vaults program is" },
    }) |c| {
        var b: B = .{ .a = a };
        b.kvaultDeposit(1, T.vault);
        b.set(c.ix, c.pos, T.other);
        try expectRefused(try b.verdict(kvaultRequest(.kvault_deposit)), c.ix, c.needle);
    }
    var vreq = kvaultRequest(.kvault_withdraw);
    vreq.mint = T.mint;
    vreq.amount = 5;
    for ([_]Case{
        .{ .ix = 0, .pos = 9, .needle = "not Token or Token-2022" },
        .{ .ix = 0, .pos = 10, .needle = "not Token or Token-2022" },
        .{ .ix = 0, .pos = 11, .needle = "the Kamino Lending program is" },
        .{ .ix = 0, .pos = 13, .needle = "the Kamino vaults program is" },
        .{ .ix = 0, .pos = 21, .needle = "not Token or Token-2022" },
        .{ .ix = 0, .pos = 22, .needle = "the instructions sysvar is" },
        .{ .ix = 0, .pos = 24, .needle = "the Kamino vaults program is" },
    }) |c| {
        var b: B = .{ .a = a };
        b.kvaultWithdraw(5, T.vault);
        b.set(c.ix, c.pos, T.other);
        try expectRefused(try b.verdict(vreq), c.ix, c.needle);
    }
}
