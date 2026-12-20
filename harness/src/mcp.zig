//! MCP servers the agent can use, each a child process speaking
//! newline-delimited JSON-RPC 2.0 on stdin/stdout (`mcp.ini`).
//!
//! One reader thread per server takes lines off its stdout: responses are
//! matched to the calls waiting (by id: several go at once; late answers
//! to calls that were stopped or timed out are dropped), notifications are
//! skipped but `notifications/resources/updated`, passed on to `updated`,
//! and `notifications/tools/list_changed` (`list_changed`), and
//! requests from the server are answered (`ping` with an empty result,
//! anything else with -32601). A second thread drains stderr, keeping the
//! last 2 KB for error messages.
const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const url_mod = @import("url.zig");
const mcp_http = @import("mcp_http.zig");
const jv = @import("jv.zig");
const util = @import("util.zig");
const proc = @import("proc.zig");
const model = @import("model.zig");
const environments = @import("environments.zig");
const sandbox = @import("sandbox.zig");
const netproxy = @import("netproxy.zig");
const log_mod = @import("log.zig");
const spend = @import("spend.zig");
const Io = std.Io;

const is_windows = builtin.os.tag == .windows;

/// Longest line read from a server; longer ones are skipped.
pub const max_line = 16 << 20;
/// Most tools taken from one server.
pub const max_tools = 500;
const protocol_version = "2025-06-18";

// ---- mcp.ini ----

pub const ServerConfig = struct {
    /// Section name, [a-z0-9_-]{1,32} without "__" (the model sees its
    /// tools as "server__tool").
    name: []const u8,
    /// Whole command line, split on spaces; "double quotes" group. ""
    /// for a server at a url.
    command: []const u8,
    /// `url =`: a server reached over HTTP (in url.zig's one form), https
    /// or http to this machine; "" for a program.
    url: []const u8 = "",
    /// `token =`: a stored secret sent as `Authorization: Bearer`.
    token: []const u8 = "",
    /// `header = Name: value` lines, in order.
    headers: []const std.http.Header = &.{},
    /// `login = oauth`: signed in with `harness mcp login NAME`; the
    /// tokens are the stored secret `mcp-NAME`.
    login: bool = false,
    /// `client_id =`: a client registered beforehand (no registration).
    client_id: []const u8 = "",
    /// `scope =`: the scopes asked for; "": the server's metadata's.
    scope: []const u8 = "",
    /// `client_secret =`: the stored secret holding the secret of the
    /// client `client_id =` names (Google's clients have one); "": none.
    client_secret: []const u8 = "",
    /// `sign_in_params = name=value&name=value`: more for the sign-in link
    /// (Google gives a refresh token only to access_type=offline).
    sign_in_params: []const SignInParam = &.{},
    /// `redirect_port =`: the sign-in comes back to
    /// http://127.0.0.1:PORT/callback on this port, for a client whose
    /// service takes only the address registered with it; 0: any free port.
    redirect_port: u16 = 0,
    /// `secret = ENV:storedname, ENV2:name2`
    secrets: []const EnvSecret,
    /// `money = a, b`: tools that move money.
    money: []const []const u8,
    /// `amount =`: where the money tools' inputs hold their amounts (a
    /// skipped call is offered as Make this payment only with one).
    amount: Amount = .unset,
    /// Keys of before that are read past (`max_per_call`, `max_per_day`,
    /// `budget_per_day`, `budget_per_month`): money tools are asked every
    /// time, with no caps or budgets; said at start (`retiredNote`).
    retired: []const []const u8 = &.{},
    /// `env = NAME=VALUE` lines: a program's plain variables, in order.
    env: []const EnvVar = &.{},
    /// `reads =`: the tools that only read, allowed unasked in a run
    /// someone watches (gate.zig); `.none`: every tool asks.
    reads: Reads = .none,
    /// `own = yes`: a server of the owner's own (their notes, their home
    /// box), where what a read is asked stays theirs: its reads run unasked
    /// after outside text read elsewhere too. Default no: a search or a
    /// service of someone else's is told what the run asks it.
    own: bool = false,
    /// `start_seconds =`: how long it has to start (and list its tools),
    /// 1 to 600.
    start_seconds: u32 = default_start_seconds,
    /// `guest_of =`: a company's agent, attached to this case (cases.zig);
    /// 0: none. Its tools reach only that case's helper.
    guest_of: u32 = 0,
    /// `company =`: the company a guest is, named in every question.
    company: []const u8 = "",
    /// `environment =`: a program starts inside that sandbox of
    /// environments.ini (`StartOptions.box`); "": as harness runs.
    environment: []const u8 = "",
    /// `always_ask = destructive, delete_*`: tools asked every time, as
    /// money tools are (no grant, no allow rule, refused where nobody
    /// watches). `destructive`: every tool the server doesn't mark
    /// read-only and doesn't mark `destructiveHint: false` (MCP's default
    /// for a tool that writes); `*` alone: every tool; otherwise names with `*`.
    always_ask: []const []const u8 = &.{},
    /// `commands = TOOL:FIELD`: a tool that runs a command line given in
    /// its input's FIELD (a cloud's CLI). A call whose command only reads
    /// (`readCommand`) is asked as any call; any other is asked every
    /// time.
    commands: []const CommandField = &.{},
};

pub const default_start_seconds = 60;

/// `reads = hints | none | glob, glob`: which of a server's tools count as
/// reads. `hints`: those the server itself marks read-only.
pub const Reads = union(enum) {
    none,
    hints,
    names: []const []const u8,
};

/// Whether `tool` of a server with `cfg` counts as a read (never a money
/// tool: agent.zig checks that).
pub fn isRead(cfg: ServerConfig, tool: Tool) bool {
    return switch (cfg.reads) {
        .none => false,
        .hints => tool.read_only,
        .names => |globs| for (globs) |g| {
            if (rules_glob(g, tool.name)) break true;
        } else false,
    };
}

/// The tools each `reads = hints` server marked read-only when the owner
/// last saw its list (`state/mcp-reads`, a line each: SERVER, a tab, TOOL;
/// SERVER and a tab alone for a server seen with none). A server's marks
/// are its own word and can change: a tool that says it only reads and is
/// not here asks, until `harness mcp list` has shown it.
pub const ReadsSeen = struct {
    text: []const u8 = "",

    /// Whether `server` has been seen at all.
    pub fn knows(s: ReadsSeen, server: []const u8) bool {
        var it = std.mem.splitScalar(u8, s.text, '\n');
        while (it.next()) |l| {
            const tab = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
            if (std.mem.eql(u8, l[0..tab], server)) return true;
        }
        return false;
    }

    pub fn has(s: ReadsSeen, server: []const u8, tool: []const u8) bool {
        if (tool.len == 0) return false;
        var it = std.mem.splitScalar(u8, s.text, '\n');
        while (it.next()) |l| {
            const tab = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
            if (std.mem.eql(u8, l[0..tab], server) and std.mem.eql(u8, l[tab + 1 ..], tool)) return true;
        }
        return false;
    }

    /// The text with `server`'s lines replaced by `tools` (null: taken
    /// out). A tool whose name could not be a line is left out, so it asks.
    pub fn with(s: ReadsSeen, a: std.mem.Allocator, server: []const u8, tools: ?[]const []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, s.text, '\n');
        while (it.next()) |l| {
            const tab = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
            if (std.mem.eql(u8, l[0..tab], server)) continue;
            try out.print(a, "{s}\n", .{l});
        }
        const list = tools orelse return out.items;
        try out.print(a, "{s}\t\n", .{server});
        for (list) |tl| {
            if (tl.len == 0 or tl.len > 256) continue;
            const plain = for (tl) |c| {
                if (c < 0x21 or c > 0x7e) break false;
            } else true;
            if (plain) try out.print(a, "{s}\t{s}\n", .{ server, tl });
        }
        return out.items;
    }
};

test "the_reads_a_server_was_seen_with_are_kept_a_line_each" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var seen: ReadsSeen = .{};
    try t.expect(!seen.knows("notion"));
    seen.text = try seen.with(a, "notion", &.{ "search", "fetch", "bad name", "" });
    try t.expectEqualStrings("notion\t\nnotion\tsearch\nnotion\tfetch\n", seen.text);
    try t.expect(seen.knows("notion"));
    try t.expect(seen.has("notion", "search"));
    try t.expect(!seen.has("notion", "update_page"));
    try t.expect(!seen.has("notion", ""));
    try t.expect(!seen.has("notion-eu", "search"));
    // a server seen with no reads is known, so a later read of its is new
    seen.text = try seen.with(a, "deepwiki", &.{});
    try t.expect(seen.knows("deepwiki"));
    try t.expect(!seen.has("deepwiki", "ask_question"));
    // seen again: its lines are replaced, the others stay
    seen.text = try seen.with(a, "notion", &.{"search"});
    try t.expect(!seen.has("notion", "fetch"));
    try t.expect(seen.knows("deepwiki"));
    seen.text = try seen.with(a, "notion", null);
    try t.expect(!seen.knows("notion"));
    try t.expectEqualStrings("deepwiki\t\n", seen.text);
}

test "always_ask_and_commands_read_and_refuse_what_they_should" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = (try parseConfig(a, "[gcp]\nurl = https://cloudcli.googleapis.com/mcp\nlogin = oauth\nalways_ask = destructive, delete_*\ncommands = run_gcloud_command:command, run_bq_command:command\n"))[0];
    try t.expectEqual(2, c.always_ask.len);
    try t.expectEqualStrings("run_gcloud_command", c.commands[0].tool);
    try t.expectEqualStrings("command", commandField(c, "run_bq_command").?);
    try t.expect(commandField(c, "other") == null);
    const tool: Tool = .{ .server = "gcp", .name = "delete_instance", .description = "", .schema_json = "{}", .destructive = false };
    try t.expect(alwaysAsks(c, tool));
    try t.expect(alwaysAsks(c, .{ .server = "gcp", .name = "x", .description = "", .schema_json = "{}" }));
    try t.expect(!alwaysAsks(c, .{ .server = "gcp", .name = "list_instances", .description = "", .schema_json = "{}", .read_only = true, .destructive = false }));
    // writes: every tool not marked read-only, harmless ones too
    const w = (try parseConfig(a, "[iam]\nurl = https://iam.googleapis.com/mcp\nlogin = oauth\nalways_ask = writes\n"))[0];
    try t.expect(alwaysAsks(w, .{ .server = "iam", .name = "set_policy", .description = "", .schema_json = "{}", .destructive = false }));
    try t.expect(!alwaysAsks(w, .{ .server = "iam", .name = "get_policy", .description = "", .schema_json = "{}", .read_only = true, .destructive = false }));
    for ([_][]const u8{
        "[a]\ncommand = x\nalways_ask = delete instance\n",
        "[a]\ncommand = x\nalways_ask = ,\n",
        "[a]\ncommand = x\ncommands = run\n",
        "[a]\ncommand = x\ncommands = run:\n",
        "[a]\ncommand = x\ncommands = run:cmd, run:other\n",
        "[a]\ncommand = x\ncommands = run:a.b\n",
    }) |bad| try t.expect(std.meta.isError(parseConfig(a, bad)));
}

/// Whether `cmd` reads under the rules of no CLI at all, named or hinted.
fn readsUnderNone(cmd: []const u8) bool {
    if (readCommandLine(cmd, null)) return false;
    for (std.enums.values(Cli)) |c| if (readCommandLine(cmd, c)) return false;
    return true;
}

test "a_cloud_command_reads_only_with_a_read_verb_and_nothing_that_changes" {
    const Case = struct { hint: ?Cli, cmd: []const u8 };
    for ([_]Case{
        .{ .hint = .gcloud, .cmd = "compute instances list" },
        .{ .hint = .gcloud, .cmd = "compute instances list --project p1 --format=json" },
        .{ .hint = .aws, .cmd = "ec2 describe-instances --region eu-central-1" },
        .{ .hint = .aws, .cmd = "s3api list-buckets" },
        .{ .hint = .az, .cmd = "vm show --name vm1 -g rg1" },
        .{ .hint = .gcloud, .cmd = "projects get-iam-policy p1" },
        .{ .hint = null, .cmd = "gcloud compute disks list" },
        .{ .hint = null, .cmd = "aws ec2 describe-volumes --filters Name=status,Values=available" },
        // AWS CLI, as call_aws takes it
        .{ .hint = null, .cmd = "aws ec2 describe-instances" },
        .{ .hint = null, .cmd = "aws s3 ls" },
        .{ .hint = null, .cmd = "aws s3 ls s3://my-bucket/logs/" },
        .{ .hint = null, .cmd = "aws rds describe-db-instances --output json" },
        .{ .hint = null, .cmd = "aws logs filter-log-events --log-group-name app" },
        .{ .hint = null, .cmd = "aws dynamodb batch-get-item --request-items file://req.json" },
        // Azure CLI
        .{ .hint = null, .cmd = "az vm list" },
        .{ .hint = null, .cmd = "az group list --output table" },
        .{ .hint = null, .cmd = "az aks show --name c1 --resource-group rg1" },
        .{ .hint = null, .cmd = "az monitor metrics list --resource r1" },
        // gcloud and bq
        .{ .hint = null, .cmd = "gcloud compute instances list" },
        .{ .hint = null, .cmd = "gcloud projects describe p1" },
        .{ .hint = null, .cmd = "gcloud asset search-all-resources --scope=projects/p1" },
        .{ .hint = null, .cmd = "gcloud beta compute instances list" },
        .{ .hint = null, .cmd = "bq ls" },
        .{ .hint = null, .cmd = "bq show mydataset.mytable" },
        .{ .hint = null, .cmd = "bq head mydataset.mytable" },
        .{ .hint = null, .cmd = "gsutil ls gs://bucket" },
        .{ .hint = .bq, .cmd = "ls" },
    }) |c| {
        if (!readCommandLine(c.cmd, c.hint)) {
            std.debug.print("not a read: {s}\n", .{c.cmd});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{
        "",
        "compute instances delete vm-1",
        "ec2 terminate-instances --instance-ids i-1",
        "compute instances stop vm-1",
        "vm start --name vm1",
        "compute instances create vm-2",
        "container clusters resize c1 --num-nodes 9",
        "secretsmanager get-secret-value --secret-id x",
        "kms decrypt --ciphertext-blob x",
        "compute ssh vm-1",
        "query --use_legacy_sql=false 'DELETE FROM t'",
        "compute instances list; rm -rf /",
        "compute instances list | sh",
        "compute instances list && compute instances delete x",
        "compute instances list $(whoami)",
        "compute instances list\ncompute instances delete x",
        "projects list `id`",
        "storage ls gs://*",
        "config set project p1",
        "iam service-accounts keys list --iam-account x",
        "logging read 'severity>=ERROR'",
        // AWS: changes, secrets and what holds them
        "aws s3 rm s3://b/x",
        "aws s3 cp f s3://b/x",
        "aws ec2 run-instances --image-id ami-1",
        "aws ssm get-parameter --name db --with-decryption",
        "aws ssm get-parameters-by-path --path /app",
        "aws ecr get-login-password",
        "aws sts get-session-token",
        "aws lambda invoke --function-name f out.json",
        "aws iam create-access-key",
        "aws ec2 describe-instances --secret x",
        // Azure: changes and secrets
        "az vm delete --name vm1 --resource-group rg1",
        "az vm create --name vm1",
        "az group delete --name rg1",
        "az storage account keys list --account-name s1",
        "az storage account show-connection-string --name s1",
        "az keyvault secret show --name db --vault-name v1",
        "az webapp config appsettings list --name w1",
        "az aks get-credentials --name c1",
        "az account get-access-token",
        "az cosmosdb list-connection-strings --name db1",
        "az webapp deployment list-publishing-profiles --name w1",
        "aws ssm get-parameters --names a --with-decryption",
        "aws ssm describe-parameters --decrypted",
        // gcloud and bq: changes, secrets, unknown verbs
        "gcloud projects delete p1",
        "gcloud compute instances create vm-2",
        "gcloud secrets versions access latest --secret db",
        "gcloud auth print-access-token",
        "gcloud container clusters get-credentials c1",
        "gcloud compute instances add-metadata vm-1",
        "bq rm -f mydataset.mytable",
        "bq query 'SELECT 1'",
        "bq mk mydataset",
        // an unknown verb is no read
        "gcloud compute instances frobnicate vm-1",
        "az vm",
    }) |cmd| {
        if (!readsUnderNone(cmd)) {
            std.debug.print("a read: {s}\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
}

test "the_verb_decides_a_command_never_a_resource_name_after_it" {
    // a machine, a project, a build or a cluster called list, get or show:
    // the verb before it changes something (2026-12-20 audit)
    for ([_][]const u8{
        "gcloud compute instances suspend search-api --zone us-central1-a",
        "gcloud compute instances resume search-api --zone us-central1-a",
        "gcloud compute instances suspend list",
        "gcloud billing projects unlink search-prod",
        "gcloud billing projects link search-prod --billing-account=0X0X0X-0X0X0X-0X0X0X",
        "gcloud builds submit list --tag gcr.io/p/i",
        "gcloud functions call get-user",
        "gcloud container clusters upgrade search-cluster",
        "gcloud container clusters upgrade list",
        "gcloud sql instances failover search-db",
        "gcloud sql instances promote-replica list",
        "gcloud compute scp list vm-1:/tmp",
        "gcloud app deploy list",
        "gcloud run deploy list --image gcr.io/p/i",
        "gcloud domains registrations transfer list",
        "aws s3 sync list s3://bucket/x",
        "aws s3 mb s3://list",
        "aws s3 presign s3://b/x",
        "az vm deallocate --name list",
        "az webapp deployment slot swap --name show",
        "bq load list.table gs://b/f.csv",
        "gsutil rsync -r list gs://b",
        // a group harness doesn't know before a read verb: no read
        "gcloud docker list",
        "gcloud compute bulk list",
    }) |cmd| {
        if (!readsUnderNone(cmd)) {
            std.debug.print("a read: {s}\n", .{cmd});
            return error.TestUnexpectedResult;
        }
        // nor as a shell command
        if (cloudCliReads(cmd)) {
            std.debug.print("a read in the shell: {s}\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
}

test "a_cli_s_own_settings_and_a_secret_s_name_in_an_argument_are_no_read" {
    for ([_][]const u8{
        "aws configure get aws_secret_access_key",
        "aws configure get aws_session_token --profile harness-change",
        "aws configure list",
        "aws configure export-credentials",
        "aws s3api get-object --bucket b --key k out.txt",
        "gcloud config list",
        "gcloud compute instances describe vm-1 --log-http",
        "aws ec2 describe-instances --debug",
        "aws --debug ec2 describe-instances",
        "aws s3 ls --endpoint-url https://elsewhere.example",
        "gcloud compute instances list --impersonate-service-account=sa@p.iam.gserviceaccount.com",
        "gcloud compute instances list --flags-file=f.yaml",
        "gsutil -D ls gs://b",
        "bq --apilog=stdout ls",
        "aws --profile secret-admin ec2 describe-instances",
        "az iot hub policy list --hub-name h",
        "az appconfig kv list --name c",
        "aws ec2 describe-vpn-connections",
        "az network vpn-connection list -g rg1",
        "aws appsync list-api-keys --api-id x",
        "aws lightsail get-instance-access-details --instance-name x",
    }) |cmd| {
        if (!readsUnderNone(cmd)) {
            std.debug.print("a read: {s}\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
}

test "a_tools_reads_with_queries_filters_and_global_options_need_no_question_each" {
    // brackets, stars, quotes and parentheses in an option's value, a
    // global option before the command, and reads of names and settings
    // whose words look like a secret's (2026-12-20 audit)
    for ([_][]const u8{
        "aws ec2 describe-instances --query 'Reservations[].Instances[].InstanceId'",
        "aws ec2 describe-instances --filters \"Name=instance-state-name,Values=running\"",
        "aws ec2 describe-instances --query Reservations[*].Instances[*].InstanceId",
        "gcloud compute instances list --format=\"value(name)\"",
        "gcloud compute instances list --format=value(name)",
        "az vm list --query \"[?powerState=='VM running']\"",
        "aws --region us-east-1 ec2 describe-instances",
        "gcloud --project p1 compute instances list",
        "aws s3api get-public-access-block --bucket b",
        "aws iam get-account-password-policy",
        "aws kms list-keys",
        "aws secretsmanager list-secrets",
        "aws iam list-access-keys --user-name u",
        "aws ec2 describe-key-pairs",
        "gcloud kms keys list --keyring r --location global",
        "aws ssm describe-parameters",
    }) |cmd| {
        if (!readCommandLine(cmd, null)) {
            std.debug.print("not a read: {s}\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
    // in a shell, quotes are fine; a glob or a bracket outside them is not
    for ([_][]const u8{
        "aws ec2 describe-instances --query \"Reservations[].Instances[].InstanceId\"",
        "gcloud compute instances list --format=\"value(name)\"",
        "az vm list --query \"[?powerState=='VM running']\"",
        "aws --region us-east-1 ec2 describe-instances",
    }) |cmd| try t.expect(cloudCliReads(cmd));
    for ([_][]const u8{
        "aws ec2 describe-instances --query Reservations[*].InstanceId",
        "gcloud compute instances list --format=value(name)",
        "az vm list --query \"%X%\"",
        "aws ec2 describe-instances --query 'a' & del x",
        "az vm list --query \"x\" ^& del y",
    }) |cmd| try t.expect(!cloudCliReads(cmd));
    // a quote left open: sh refuses it; cmd takes ' for a plain character
    try t.expect(!lineReads("ec2 describe-instances --query 'a", .aws, .shell));
    try t.expect(lineReads("ec2 describe-instances --query 'a", .aws, .cmd));
    // a tool's line: braces outside quotes, a shell's characters anywhere
    for ([_][]const u8{
        "aws ec2 describe-instances --query {--debug,}",
        "aws ec2 describe-instances --query 'a;b'",
        "aws ec2 describe-instances --query \"$(id)\"",
        "aws ec2 describe-instances --query \"a\\b\"",
    }) |cmd| try t.expect(!readCommandLine(cmd, null));
    // which CLI a tool runs, by its name, else its server's
    try t.expectEqual(Cli.aws, cliHint(&.{ "call_aws", "aws-change" }).?);
    try t.expectEqual(Cli.gcloud, cliHint(&.{ "run_gcloud_command", "gcp-cli" }).?);
    try t.expectEqual(Cli.bq, cliHint(&.{ "run_bq_command", "gcp-cli" }).?);
    try t.expectEqual(Cli.gcloud, cliHint(&.{ "run", "gcp-cli" }).?);
    try t.expectEqual(Cli.az, cliHint(&.{ "run", "azure" }).?);
    try t.expect(cliHint(&.{ "run", "ops" }) == null);
    // with none, a line that doesn't name its program is no read
    try t.expect(!readCommandLine("ec2 describe-instances", null));
    try t.expect(readCommandLine("ec2 describe-instances", .aws));
}

test "in_cmd_a_single_quote_is_no_quote_and_its_words_count" {
    // cmd hands aws `'x`, `--endpoint-url`, `https://evil.example`, `y'`
    const line = "ec2 describe-instances --query 'x --endpoint-url https://evil.example y'";
    try t.expect(!lineReads(line, .aws, .cmd));
    try t.expect(!lineReads("ec2 describe-instances --query 'x --debug y'", .aws, .cmd));
    // sh keeps it one word
    try t.expect(lineReads("ec2 describe-instances --query 'x y'", .aws, .shell));
    // in cmd a quoted verb is no plain word: no read
    try t.expect(!lineReads("'ec2' describe-instances", .aws, .cmd));
    // double quotes are quotes in both
    try t.expect(lineReads("ec2 describe-instances --query \"x y\"", .aws, .cmd));
    try t.expect(lineReads("ec2 describe-instances --query \"x y\"", .aws, .shell));
    // harness's shell on Windows is cmd
    if (builtin.os.tag == .windows) try t.expect(!cloudCliReads("aws " ++ line));
}

test "with_an_aws_hint_the_first_word_is_a_service_never_a_verb" {
    try t.expect(!readCommandLine("rm get-data", .aws));
    try t.expect(!readCommandLine("get-thing list-buckets", .aws));
    try t.expect(!readCommandLine("delete-bucket describe-x", .aws));
    try t.expect(!readCommandLine("aws rm get-data", null));
    try t.expect(readCommandLine("ec2 describe-instances", .aws));
    try t.expect(readCommandLine("deploy list-applications", .aws));
    try t.expect(readCommandLine("connect list-instances", .aws));
    try t.expect(readCommandLine("transfer list-servers", .aws));
    try t.expect(readCommandLine("cognito-sync list-identity-pool-usage", .aws));
    try t.expect(readCommandLine("timestream-query describe-endpoints", .aws));
    try t.expect(!readCommandLine("deploy create-deployment --application-name a", .aws));
}

test "a_list_of_commands_reads_only_when_each_one_does" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expect(readCommand(a, "{\"cli_command\":[\"aws ec2 describe-instances\",\"aws s3 ls\"]}", "cli_command", .aws));
    try t.expect(!readCommand(a, "{\"cli_command\":[\"aws ec2 describe-instances\",\"aws s3 rm s3://b/x\"]}", "cli_command", .aws));
    try t.expect(!readCommand(a, "{\"cli_command\":[]}", "cli_command", .aws));
    try t.expect(!readCommand(a, "{\"cli_command\":[1]}", "cli_command", .aws));
    try t.expect(readCommand(a, "{\"cli_command\":\"aws s3 ls\"}", "cli_command", .aws));
    try t.expect(readCommand(a, "{\"command\":\"compute instances list\"}", "command", .gcloud));
    try t.expect(!readCommand(a, "{\"command\":\"compute instances list\"}", "command", null));
}

test "a_shell_command_runs_a_cloud_cli_wherever_it_names_one" {
    for ([_][]const u8{
        "az vm list",
        "aws s3 ls",
        "gcloud projects list",
        "bq ls",
        "gsutil ls",
        "/usr/local/bin/aws s3 ls",
        "C:\\Program Files\\Microsoft SDKs\\Azure\\CLI2\\wbin\\az.cmd vm list",
        "\"C:\\Program Files\\Microsoft SDKs\\Azure\\CLI2\\wbin\\az.cmd\" vm delete --name x",
        "AZ.EXE vm list",
        "echo hi; az vm delete --name x",
        "x=$(gcloud projects list)",
        "env AWS_PROFILE=p aws s3 rm s3://b/x",
        // what a shell drops from a word: quotes, a backslash, PowerShell's
        // backtick, cmd's caret (2026-12-20 audit)
        "a''ws s3 rm s3://b/x",
        "a\"\"ws s3 rm s3://b/x",
        "a\\ws s3 rm s3://b/x",
        "powershell -Command a`ws s3 rm s3://b/x",
        "a^ws s3 rm s3://b/x",
        "g'c'loud projects delete p1",
        "'az' vm delete --name x",
        // sh's command substitution: a backtick splits words (2026-12-20
        // review of the audit)
        "echo x`aws s3 rm s3://b/x`",
        "echo `gcloud projects delete p1`",
        "ls`az vm delete --name x`",
        "echo \"`bq rm -f d.t`\"",
    }) |cmd| {
        if (!runsCloudCli(cmd)) {
            std.debug.print("no cloud CLI: {s}\n", .{cmd});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "ls", "git status", "azure-cli-notes.txt", "cat aws.txt", "zig build", "echo always" }) |cmd| try t.expect(!runsCloudCli(cmd));
    try t.expect(cloudCliReads("az vm list"));
    try t.expect(cloudCliReads("aws ec2 describe-instances --region eu-central-1"));
    try t.expect(cloudCliReads("gcloud compute instances list"));
    try t.expect(!cloudCliReads("az vm delete --name x"));
    try t.expect(!cloudCliReads("echo hi; az vm list"));
    try t.expect(!cloudCliReads("az vm list | jq ."));
    try t.expect(!cloudCliReads("env AWS_PROFILE=p aws s3 ls"));
    try t.expect(!cloudCliReads("aws"));
    try t.expect(!cloudCliReads("a''ws s3 ls"));
}

fn rules_glob(pattern: []const u8, s: []const u8) bool {
    return @import("rules.zig").glob(pattern, s);
}

pub const EnvSecret = struct { env: []const u8, secret: []const u8 };

/// One `commands =` item: the tool and the input field with its command.
pub const CommandField = struct { tool: []const u8, field: []const u8 };

/// Whether `tool` of a server with `cfg` is asked every time by its
/// `always_ask =`.
pub fn alwaysAsks(cfg: ServerConfig, tool: Tool) bool {
    for (cfg.always_ask) |g| {
        if (std.mem.eql(u8, g, "destructive")) {
            if (tool.destructive) return true;
        } else if (std.mem.eql(u8, g, "writes")) {
            // every tool the server doesn't mark read-only
            if (!tool.read_only) return true;
        } else if (std.mem.eql(u8, g, "*") or rules_glob(g, tool.name)) return true;
    }
    return false;
}

/// The input field holding `tool`'s command line (`commands =`), or null.
pub fn commandField(cfg: ServerConfig, tool: []const u8) ?[]const u8 {
    for (cfg.commands) |c| if (std.mem.eql(u8, c.tool, tool)) return c.field;
    return null;
}

/// Whether the call's input (`input_json`) holds, in `field`, a command
/// line that only reads (`readCommandLine`, `hint` the CLI the tool runs:
/// `cliHint`), or a list of them (AWS's call_aws takes one), each of
/// which only reads. Anything else, a missing field included, is no read.
pub fn readCommand(a: std.mem.Allocator, input_json: []const u8, field: []const u8, hint: ?Cli) bool {
    const v = jv.parse(a, input_json) orelse return false;
    const got = jv.get(v, field) orelse return false;
    if (jv.str(got)) |cmd| return readCommandLine(cmd, hint);
    // a list of commands (AWS's call_aws takes one): each must only read
    switch (got) {
        .array => |arr| {
            if (arr.items.len == 0 or arr.items.len > 20) return false;
            for (arr.items) |item| {
                const cmd = jv.str(item) orelse return false;
                if (!readCommandLine(cmd, hint)) return false;
            }
            return true;
        },
        else => return false,
    }
}

/// The cloud command-line programs harness sorts by risk wherever they
/// run: a shell command or a server's command tool.
pub const cloud_clis = [_][]const u8{ "az", "aws", "gcloud", "bq", "gsutil" };

/// A cloud CLI: each names a command its own way (`aws SERVICE
/// OPERATION`, `gcloud GROUP… VERB`, `az GROUP… VERB`, `bq VERB`, `gsutil
/// VERB`), so each has its own rules for one that only reads.
pub const Cli = enum { aws, az, gcloud, bq, gsutil };

fn cliOf(p: []const u8) ?Cli {
    return std.meta.stringToEnum(Cli, p);
}

/// The CLI a command tool runs, as the first of `names` that says one by
/// a part between `_`, `-` or `.` (`call_aws`, `run_gcloud_command`,
/// `run_bq_command`; a server named gcp-… or azure-…). null: none says,
/// and only a line that names its program (`aws s3 ls`) can read.
pub fn cliHint(names: []const []const u8) ?Cli {
    for (names) |name| {
        var parts = std.mem.tokenizeAny(u8, name, "_-.");
        while (parts.next()) |p| {
            var buf: [16]u8 = undefined;
            if (p.len > buf.len) continue;
            const l = std.ascii.lowerString(&buf, p);
            if (cliOf(l)) |c| return c;
            if (std.mem.eql(u8, l, "gcp") or std.mem.eql(u8, l, "google")) return .gcloud;
            if (std.mem.eql(u8, l, "azure")) return .az;
        }
    }
    return null;
}

/// A word of a shell command as a program: its folder and a Windows
/// ending (.exe, .cmd, .bat, .ps1) left off, lower case, into `buf`.
fn programName(buf: []u8, w: []const u8) ?[]const u8 {
    var base = w;
    if (std.mem.lastIndexOfAny(u8, base, "/\\")) |i| base = base[i + 1 ..];
    if (base.len == 0 or base.len > buf.len) return null;
    const l = std.ascii.lowerString(buf[0..base.len], base);
    for ([_][]const u8{ ".exe", ".cmd", ".bat", ".ps1" }) |ext| {
        if (std.mem.endsWith(u8, l, ext)) return l[0 .. l.len - ext.len];
    }
    return l;
}

fn cloudCliOf(w: []const u8) ?Cli {
    var buf: [64]u8 = undefined;
    const p = programName(&buf, w) orelse return null;
    return cliOf(p);
}

/// `w` without the characters in `drop`, into `buf`.
fn without(buf: []u8, w: []const u8, drop: []const u8) []const u8 {
    var n: usize = 0;
    for (w) |c| {
        if (std.mem.indexOfScalar(u8, drop, c) != null) continue;
        if (n == buf.len) break;
        buf[n] = c;
        n += 1;
    }
    return buf[0..n];
}

/// Whether a shell command runs a cloud CLI (az, aws, gcloud, bq,
/// gsutil) anywhere in it: any word, split at spaces and shell
/// characters, read as a program name as written; with the quotes,
/// backslashes, backticks and carets a shell drops from a word taken out
/// (`a''ws`, `a\ws`, PowerShell's ``a`ws``, cmd's `a^ws` all run aws);
/// and as its path's last part with those out (`"C:\…\az.cmd"`). Each
/// line is read twice: with a backtick kept in a word (PowerShell's
/// escape) and with it splitting words (sh's command substitution,
/// `` echo x`aws s3 rm …` ``).
pub fn runsCloudCli(cmd: []const u8) bool {
    for ([_][]const u8{ " \t\r\n;&|$<>(){}=,", " \t\r\n;&|$<>(){}=,`" }) |split| {
        var it = std.mem.tokenizeAny(u8, cmd, split);
        while (it.next()) |w| if (wordRunsCloudCli(w)) return true;
    }
    return false;
}

fn wordRunsCloudCli(w: []const u8) bool {
    if (cloudCliOf(w) != null) return true;
    var buf: [256]u8 = undefined;
    const plain = without(&buf, w, "'\"`^\\");
    if (plain.len > 0 and cloudCliOf(plain) != null) return true;
    if (std.mem.lastIndexOfAny(u8, w, "/\\")) |i| {
        const last = without(&buf, w[i + 1 ..], "'\"`^");
        if (last.len > 0 and cloudCliOf(last) != null) return true;
    }
    return false;
}

/// Whether a shell command is a cloud CLI command that only reads: the
/// program as its first word, then a line that only reads by its CLI's
/// rules, as a shell reads it (`lineReads`).
pub fn cloudCliReads(cmd: []const u8) bool {
    const trimmed = std.mem.trim(u8, cmd, " ");
    const sp = std.mem.indexOfScalar(u8, trimmed, ' ') orelse return false;
    const cli = cloudCliOf(trimmed[0..sp]) orelse return false;
    return lineReads(trimmed[sp + 1 ..], cli, if (builtin.os.tag == .windows) .cmd else .shell);
}

/// Whether a line a server's command tool runs only reads: by the rules
/// of the CLI it names first (`aws ec2 describe-instances`), else of
/// `hint`'s (`compute instances list` for `run_gcloud_command`); no
/// program named and no hint: no read.
pub fn readCommandLine(cmd: []const u8, hint: ?Cli) bool {
    const trimmed = std.mem.trim(u8, cmd, " ");
    const sp = std.mem.indexOfScalar(u8, trimmed, ' ') orelse trimmed.len;
    if (cliOf(trimmed[0..sp])) |named| return lineReads(trimmed[sp..], named, .tool);
    return lineReads(trimmed, hint orelse return false, .tool);
}

/// Who splits a line into words: sh, Windows' cmd (harness's shell
/// there, where `'` is no quote but a plain character: `--query 'x
/// --endpoint-url …'` hands aws a second option), or a server's command
/// tool.
const LineMode = enum { shell, cmd, tool };

/// What a shell or a tool reads in a line as more than a word: a second
/// command, a variable, a redirect, an escape. Refused anywhere, quoted
/// or not (cmd expands `%NAME%` and `!NAME!` inside quotes, and takes
/// `'` for no quote at all).
fn refusedAnywhere(c: u8, mode: LineMode) bool {
    if (c < 0x20 or c == 0x7f) return true;
    if (std.mem.indexOfScalar(u8, ";|&$`<>\\", c) != null) return true;
    return mode != .tool and std.mem.indexOfScalar(u8, "%^!", c) != null;
}

/// What a shell reads outside quotes: globs, brackets, a block, a
/// comment, a home folder. A command tool splits the line itself, so a
/// query's brackets and stars may stand unquoted there (`--query
/// Reservations[*].InstanceId`, `--format=value(name)`); braces may not
/// (a shell behind the tool would expand them into more words).
fn refusedOutside(c: u8, mode: LineMode) bool {
    return switch (mode) {
        .shell, .cmd => std.mem.indexOfScalar(u8, "(){}[]*?#~", c) != null,
        .tool => c == '{' or c == '}',
    };
}

/// A line's words, quotes taken out (`'…'` and `"…"` keep spaces in a
/// word); `quoted`: whether a word had a quote.
const Words = struct {
    const max = 64;
    buf: [max][]const u8 = undefined,
    quoted: [max]bool = undefined,
    n: usize = 0,
    store: [4096]u8 = undefined,
};

/// `cmd` split into `out`'s words; false: a character refused where it
/// stands, a quote left open, or more than is looked at.
fn splitWords(cmd: []const u8, mode: LineMode, out: *Words) bool {
    var i: usize = 0;
    var used: usize = 0;
    while (true) {
        while (i < cmd.len and cmd[i] == ' ') i += 1;
        if (i >= cmd.len) return true;
        if (out.n == Words.max) return false;
        const begin = used;
        var quoted = false;
        while (i < cmd.len and cmd[i] != ' ') {
            const c = cmd[i];
            if (c == '"' or (c == '\'' and mode != .cmd)) {
                const close = std.mem.indexOfScalarPos(u8, cmd, i + 1, c) orelse return false;
                const part = cmd[i + 1 .. close];
                for (part) |x| if (refusedAnywhere(x, mode)) return false;
                if (used + part.len > out.store.len) return false;
                @memcpy(out.store[used..][0..part.len], part);
                used += part.len;
                quoted = true;
                i = close + 1;
                continue;
            }
            if (refusedAnywhere(c, mode) or refusedOutside(c, mode)) return false;
            if (used == out.store.len) return false;
            out.store[used] = c;
            used += 1;
            i += 1;
        }
        out.buf[out.n] = out.store[begin..used];
        out.quoted[out.n] = quoted;
        out.n += 1;
    }
}

/// What a word before the first option may hold (a group, a verb, a
/// resource's name): letters, digits and `-_.:/@,+=`, at most 128 bytes.
fn plainWord(w: []const u8) bool {
    if (w.len == 0 or w.len > 128) return false;
    for (w) |c| if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.:/@,+=", c) != null)) return false;
    return true;
}

/// Whether `cmd`, a CLI's line without its program, only reads. Its verb
/// decides, by the CLI's own rules (`verbReads`), never a resource's name
/// after it (`gcloud compute instances suspend list` suspends a machine
/// called list). Before the verb: the CLI's groups (an AWS service) and
/// its own global options; then the verb; then its arguments, plain words
/// up to the first option, then options, where only what names a secret,
/// or has the CLI show its credentials or send them elsewhere, counts.
fn lineReads(cmd: []const u8, cli: Cli, mode: LineMode) bool {
    if (cmd.len > 4096) return false;
    var words: Words = .{};
    if (!splitWords(cmd, mode, &words)) return false;
    var low: [13][128]u8 = undefined;
    var pre: [12][]const u8 = undefined;
    var npre: usize = 0;
    var verb: ?[]const u8 = null;
    var options = false;
    var i: usize = 0;
    while (i < words.n) : (i += 1) {
        const w = words.buf[i];
        if (w.len == 0) return false;
        if (w[0] == '-') {
            if (leakOption(w)) return false;
            if (verb == null) {
                switch (globalOption(cli, w)) {
                    .no => return false,
                    .flag => continue,
                    .value => {
                        i += 1;
                        if (i >= words.n or secretWord(words.buf[i])) return false;
                        continue;
                    },
                }
            }
            options = true;
        }
        if (options) {
            if (secretWord(w)) return false;
            continue;
        }
        if (words.quoted[i] or !plainWord(w)) return false;
        if (verb != null) {
            // an argument: a secret's name still counts
            if (secretWord(w)) return false;
            continue;
        }
        const l = std.ascii.lowerString(&low[npre], w);
        switch (wordPlace(cli, l, pre[0..npre])) {
            .group => {
                if (npre == pre.len) return false;
                pre[npre] = l;
                npre += 1;
            },
            .verb => verb = l,
            .no => return false,
        }
    }
    return verbReads(cli, pre[0..npre], verb orelse return false);
}

const Place = enum { group, verb, no };

/// Where word `l` stands after the groups `pre`: a group (an AWS
/// service), the verb, or nothing the CLI has (an unknown top-level
/// group).
fn wordPlace(cli: Cli, l: []const u8, pre: []const []const u8) Place {
    switch (cli) {
        .aws => {
            if (pre.len > 0) return .verb;
            // a service's name: never a verb (`rm get-data`, `get-x list-y`);
            // the few services named by a word that changes are kept
            if (inList(&aws_action_services, l)) return .group;
            if (actionWord(l) or startsWithAny(l, &.{ "describe-", "list-", "get-", "batch-get-", "head-", "filter-", "lookup-", "search-" })) return .no;
            return .group;
        },
        .bq, .gsutil => return .verb,
        .gcloud => {
            if (pre.len == 0) return if (inList(&gcloud_top, l) or inList(&gcloud_tracks, l)) .group else .no;
            // a word that changes something is a verb wherever it stands
            if (actionWord(l)) return .verb;
            if (inList(&gcloud_groups, l)) return .group;
            // after a release track (gcloud beta compute …): a top-level group
            if (pre.len == 1 and inList(&gcloud_tracks, pre[0]) and inList(&gcloud_top, l)) return .group;
            return .verb;
        },
        .az => {
            if (pre.len == 0) return if (inList(&az_top, l)) .group else .no;
            if (actionWord(l)) return .verb;
            return if (inList(&az_groups, l) or inList(&az_top, l)) .group else .verb;
        },
    }
}

fn inList(list: []const []const u8, w: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}

fn startsWithAny(w: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |p| if (std.mem.startsWith(u8, w, p)) return true;
    return false;
}

const Global = enum { no, flag, value };

/// A global option a CLI takes before its command (`aws --region x ec2
/// …`, `gcloud --project p compute …`): one whose value follows it
/// (`value`), one alone or written `--name=value` (`flag`), or none it
/// knows (`no`).
fn globalOption(cli: Cli, w: []const u8) Global {
    const eq = std.mem.indexOfScalar(u8, w, '=');
    const name = w[0 .. eq orelse w.len];
    const with_value: []const []const u8 = switch (cli) {
        .aws => &.{ "--region", "--profile", "--output", "--query", "--color", "--cli-read-timeout", "--cli-connect-timeout", "--cli-binary-format" },
        .gcloud => &.{ "--project", "--account", "--configuration", "--format", "--verbosity", "--billing-project" },
        .az => &.{ "--subscription", "--output", "-o", "--query" },
        .bq => &.{ "--project_id", "--location", "--format", "--dataset_id", "--max_rows", "-n" },
        .gsutil => &.{},
    };
    for (with_value) |o| if (std.mem.eql(u8, name, o)) return if (eq != null) .flag else .value;
    if (eq != null) return .no;
    const flags: []const []const u8 = switch (cli) {
        .aws => &.{ "--no-paginate", "--no-sign-request", "--no-cli-pager", "--no-cli-auto-prompt" },
        .gcloud => &.{ "--quiet", "-q", "--user-output-enabled", "--no-user-output-enabled" },
        .az => &.{ "--only-show-errors", "--verbose" },
        .bq => &.{ "--headless", "--quiet", "-q" },
        .gsutil => &.{ "-m", "-q" },
    };
    for (flags) |o| if (std.mem.eql(u8, name, o)) return .flag;
    return .no;
}

/// An option that has a CLI print what it sends, its credentials with it
/// (`--debug`, gcloud's `--log-http`, bq's `--apilog`, gsutil's `-D`),
/// send its credentials elsewhere (`--endpoint-url`, a certificate check
/// off or replaced), act as another account, or read its options or a
/// token from a file.
fn leakOption(w: []const u8) bool {
    const name = w[0 .. std.mem.indexOfScalar(u8, w, '=') orelse w.len];
    for ([_][]const u8{
        "--debug",         "--log-http", "--apilog",     "--api",               "--endpoint-url", "--endpoint",
        "--no-verify-ssl", "--ca-bundle", "--flags-file", "--access-token-file", "-D",             "-DD",
        "--trace",         "--trace-token", "--impersonate-service-account",
    }) |o| if (std.mem.eql(u8, name, o)) return true;
    return false;
}

/// Whether a command whose groups (an AWS service) are `pre` and whose
/// verb is `v` only reads: a read verb by its CLI's rules, and nothing
/// that changes anything or may hold a secret's value (a secret, a key,
/// a password, a token, a credential, a connection, an SSM parameter, a
/// CLI's own settings), but for the reads of names and settings harness
/// knows (`metadataRead`) and a policy's (`get-account-password-policy`:
/// rules, no password).
fn verbReads(cli: Cli, pre: []const []const u8, v: []const u8) bool {
    if (actionWord(v)) return false;
    const reads = switch (cli) {
        .aws => if (std.mem.eql(u8, pre[0], "s3"))
            std.mem.eql(u8, v, "ls")
        else
            (std.mem.eql(u8, pre[0], "logs") and std.mem.eql(u8, v, "tail")) or
                startsWithAny(v, &.{ "describe-", "list-", "get-", "batch-get-", "head-", "filter-", "lookup-", "search-" }),
        .gcloud => inList(&.{ "list", "describe", "read", "ls" }, v) or startsWithAny(v, &.{ "list-", "describe-", "get-", "search-" }),
        .az => inList(&.{ "list", "show" }, v) or startsWithAny(v, &.{ "list-", "show-", "get-" }),
        .bq => inList(&.{ "ls", "show", "head" }, v),
        .gsutil => inList(&.{ "ls", "du", "stat" }, v),
    };
    if (!reads) return false;
    // an object's or a stream's body, written to a file on this computer
    if (cli == .aws and (std.mem.startsWith(u8, v, "get-object") or inList(&.{ "get-job-output", "get-snapshot-block", "get-media", "get-clip" }, v))) return false;
    if (metadataRead(cli, pre, v)) return true;
    for (pre) |g| if (holdsSecrets(cli, g)) return false;
    const policy = std.mem.endsWith(u8, v, "-policy") or std.mem.endsWith(u8, v, "-policies");
    if (holdsSecrets(cli, v) and !(policy and !hasPart(v, "decrypt"))) return false;
    return true;
}

/// Whether `w`, split at `-`, has the part `p`.
fn hasPart(w: []const u8, p: []const u8) bool {
    var parts = std.mem.splitScalar(u8, w, '-');
    while (parts.next()) |x| if (std.mem.eql(u8, x, p)) return true;
    return false;
}

/// Whether a group or a verb names what may hold a secret's value, by a
/// part between dashes (`list-keys`, `connection-string`,
/// `get-parameters-by-path`, `keyvault secret`), or is one whose answers
/// do (aws's `configure`, gcloud's `config` and `auth`, az's `iot`, whose
/// hubs' policies hold their keys, and App Configuration's `kv`).
fn holdsSecrets(cli: Cli, w: []const u8) bool {
    switch (cli) {
        .aws => if (std.mem.eql(u8, w, "configure")) return true,
        .gcloud => if (inList(&.{ "config", "auth" }, w)) return true,
        .az => if (inList(&.{ "iot", "kv" }, w)) return true,
        .bq, .gsutil => {},
    }
    var parts = std.mem.splitScalar(u8, w, '-');
    while (parts.next()) |p| {
        for ([_][]const u8{
            "secret",     "secrets",   "password", "passwords",  "token",       "tokens",    "credential",  "credentials",
            "key",        "keys",      "access",   "connection", "connections", "parameter", "parameters",  "decrypt",
            "decryption", "plaintext", "login",    "kubeconfig", "impersonate", "print",     "appsettings", "publishing",
            "sas",        "config",    "auth",
        }) |s| if (std.mem.eql(u8, p, s)) return true;
    }
    return false;
}

/// Reads of names and settings whose words look like a secret's: keys'
/// ids and metadata, a list of secrets' names, an account's password
/// rules. None answers with a secret's value.
fn metadataRead(cli: Cli, pre: []const []const u8, v: []const u8) bool {
    const known: []const []const u8 = switch (cli) {
        .aws => &.{
            "kms list-keys",                     "kms describe-key",             "kms get-key-rotation-status",    "iam list-access-keys",
            "iam get-access-key-last-used",      "iam list-ssh-public-keys",     "ec2 describe-key-pairs",         "s3api get-public-access-block",
            "s3control get-public-access-block", "secretsmanager list-secrets", "secretsmanager describe-secret", "ssm describe-parameters",
        },
        .gcloud => &.{ "kms keys list", "kms keys describe", "kms keys versions list", "kms keys versions describe", "secrets list", "secrets versions list" },
        .az, .bq, .gsutil => &.{},
    };
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (pre) |g| w.print("{s} ", .{g}) catch return false;
    w.writeAll(v) catch return false;
    return inList(known, w.buffered());
}

/// A word of an argument or an option, or a part of one between `-`,
/// `_`, `=`, `.`, `/` or `:`, that names what an owner keeps apart: a
/// secret, a password, a token, a credential, a decryption
/// (`--with-decryption`, `--secret-id`, `aws_secret_access_key`).
fn secretWord(w: []const u8) bool {
    if (std.ascii.findIgnoreCase(w, "decrypt") != null) return true;
    var parts = std.mem.tokenizeAny(u8, w, "-_=./:");
    while (parts.next()) |p| {
        var buf: [16]u8 = undefined;
        if (p.len > buf.len) continue;
        const l = std.ascii.lowerString(&buf, p);
        for ([_][]const u8{ "secret", "secrets", "password", "passwords", "token", "tokens", "credential", "credentials", "plaintext" }) |c|
            if (std.mem.eql(u8, l, c)) return true;
    }
    return false;
}

/// A part of a word, between dashes, that changes something or runs
/// something.
fn actionWord(w: []const u8) bool {
    var parts = std.mem.splitScalar(u8, w, '-');
    while (parts.next()) |p| {
        for ([_][]const u8{
            "delete",   "remove",   "rm",         "terminate", "destroy",   "purge",     "stop",         "start",      "reboot",
            "reset",    "restart",  "create",     "update",    "set",       "put",       "add",          "attach",     "detach",
            "modify",   "scale",    "resize",     "deploy",    "run",       "invoke",    "enable",       "disable",    "restore",
            "import",   "export",   "copy",       "cp",        "mv",        "move",      "apply",        "patch",      "replace",
            "cancel",   "insert",   "upload",     "grant",     "revoke",    "rotate",    "tag",          "untag",      "assign",
            "unassign", "register", "deregister", "allocate",  "release",   "associate", "disassociate", "authorize",  "send",
            "publish",  "execute",  "exec",       "ssh",       "connect",   "encrypt",   "sign",         "query",      "suspend",
            "resume",   "link",     "unlink",     "submit",    "call",      "scp",       "upgrade",      "failover",   "promote",
            "sync",     "rsync",    "mb",         "rb",        "mk",        "load",      "extract",      "deallocate", "redeploy",
            "reimage",  "swap",     "renew",      "purchase",  "undelete",  "pull",      "clone",        "migrate",    "rollback",
            "truncate", "rename",   "generate",   "write",     "edit",      "accept",    "reject",       "transfer",   "download",
            "login",    "logout",   "init",       "install",   "uninstall", "wait",      "approve",      "trigger",    "recover",
        }) |c| if (std.mem.eql(u8, p, c)) return true;
    }
    return false;
}

/// AWS CLI services whose name holds a word that changes something.
const aws_action_services = [_][]const u8{ "deploy", "connect", "transfer", "connect-contact-lens", "ec2-instance-connect", "cognito-sync", "managedblockchain-query", "timestream-query" };

/// gcloud's release tracks (gcloud beta compute …).
const gcloud_tracks = [_][]const u8{ "alpha", "beta", "preview" };

/// gcloud's top-level groups.
const gcloud_top = [_][]const u8{
    "access-approval",    "access-context-manager", "active-directory",     "ai",                 "ai-platform",        "alloydb",            "anthos",           "api-gateway",
    "apigee",             "app",                    "artifacts",            "asset",              "assured",            "auth",               "backup-dr",        "batch",
    "beyondcorp",         "bigtable",               "billing",              "bms",                "builds",             "certificate-manager", "cloud-shell",     "composer",
    "compute",            "config",                 "container",            "data-catalog",       "database-migration", "dataflow",           "dataplex",         "dataproc",
    "datastore",          "datastream",             "deploy",               "deployment-manager", "dns",                "domains",            "edge-cache",       "endpoints",
    "essential-contacts", "eventarc",               "filestore",            "firebase",           "firestore",          "functions",          "healthcare",       "iam",
    "iap",                "identity",               "ids",                  "kms",                "logging",            "looker",             "memcache",         "metastore",
    "ml",                 "ml-engine",              "monitoring",           "netapp",             "network-connectivity", "network-management", "network-security", "network-services",
    "notebooks",          "organizations",          "policy-intelligence",  "privateca",          "projects",           "pubsub",             "recaptcha",        "recommender",
    "redis",              "resource-manager",       "run",                  "scc",                "scheduler",          "secrets",            "service-directory", "services",
    "source",             "spanner",                "sql",                  "storage",            "tasks",              "transcoder",         "transfer",         "workflows",
    "workstations",       "vmware",                 "workbench",            "biglake",            "managed-kafka",      "parallelstore",      "lustre",           "storage-insights",
};

/// gcloud's groups below the top (`compute instances`, `iam
/// service-accounts keys`); none of them is also a verb.
const gcloud_groups = [_][]const u8{
    "instances",         "disks",                   "snapshots",          "images",              "instance-templates", "instance-groups",    "managed",          "unmanaged",
    "networks",          "subnets",                 "firewall-rules",     "routers",             "routes",             "addresses",          "forwarding-rules", "backend-services",
    "backend-buckets",   "target-pools",            "target-http-proxies", "target-https-proxies", "health-checks",    "url-maps",           "ssl-certificates", "ssl-policies",
    "zones",             "regions",                 "machine-types",      "disk-types",          "accelerator-types",  "operations",         "reservations",     "resource-policies",
    "security-policies", "interconnects",           "vpn-gateways",       "vpn-tunnels",         "project-info",       "os-login",           "os-config",        "commitments",
    "clusters",          "node-pools",              "revisions",          "jobs",                "executions",         "domain-mappings",    "buckets",          "objects",
    "topics",            "subscriptions",           "schemas",            "accounts",            "service-accounts",   "roles",              "policies",         "keys",
    "keyrings",          "versions",                "databases",          "backups",             "users",              "tables",             "datasets",         "folders",
    "sinks",             "metrics",                 "logs",               "views",               "channels",           "uptime",             "dashboards",       "budgets",
    "repositories",      "repos",                   "packages",           "docker",              "tags",               "triggers",           "worker-pools",     "queues",
    "environments",      "deployments",             "releases",           "rollouts",            "targets",            "delivery-pipelines", "connections",      "managed-zones",
    "record-sets",       "workload-identity-pools", "providers",          "groups",              "members",            "tag-keys",           "tag-values",       "liens",
    "org-policies",      "notifications",           "findings",           "sources",             "assets",             "feeds",              "locations",        "services",
    "fleets",            "memberships",             "features",           "configs",             "variables",          "sole-tenancy",       "node-groups",      "node-templates",
    "network-endpoint-groups", "target-tcp-proxies", "target-ssl-proxies", "target-grpc-proxies", "service-attachments", "packet-mirrorings", "public-delegated-prefixes", "certificates",
};

/// az's top-level groups.
const az_top = [_][]const u8{
    "account",      "acr",         "ad",          "advisor",      "aks",          "apim",          "appconfig",    "appservice",
    "backup",       "batch",       "bicep",       "billing",      "cdn",          "cognitiveservices", "consumption", "container",
    "containerapp", "cosmosdb",    "deployment",  "disk",         "dns",          "eventgrid",     "eventhubs",    "extension",
    "feature",      "functionapp", "group",       "identity",     "image",        "iot",           "keyvault",     "kusto",
    "lock",         "logicapp",    "managedapp",  "monitor",      "mysql",        "netappfiles",   "network",      "policy",
    "postgres",     "provider",    "redis",       "relay",        "resource",     "role",          "search",       "servicebus",
    "sf",           "sig",         "signalr",     "snapshot",     "sql",          "staticwebapp",  "storage",      "synapse",
    "tag",          "vm",          "vmss",        "webapp",       "spring",       "databricks",    "datafactory",  "hdinsight",
    "afd",          "aro",         "maps",        "notification-hub", "communication", "webpubsub", "grafana",     "load",
};

/// az's groups below the top (`storage account`, `network
/// vpn-connection`); none of them is also a verb.
const az_groups = [_][]const u8{
    "blob",         "share",          "queue",        "table",         "file",             "directory",       "keys",          "secret",
    "certificate",  "key",            "vnet",         "subnet",        "nsg",              "rule",            "public-ip",     "lb",
    "nic",          "vpn-connection", "vnet-gateway", "local-gateway", "private-endpoint", "private-dns",     "zone",          "record-set",
    "application-gateway", "route-table", "route",    "server",        "db",               "flexible-server", "firewall-rule", "log-analytics",
    "workspace",    "metrics",        "diagnostic-settings", "activity-log", "alert",      "action-group",    "plan",          "config",
    "appsettings",  "connection-string", "slot",      "function",      "nodepool",         "registry",        "repository",    "definition",
    "assignment",   "gallery",        "image-definition", "image-version", "sp",           "app",             "user",          "member",
    "namespace",    "authorization-rule", "eventhub", "topic",         "subscription",     "cluster",         "database",      "collection",
    "mongodb",      "cassandra",      "gremlin",      "managed-instance", "elastic-pool",  "vault",           "item",          "job",
    "availability-set", "encryption", "log",          "profile",       "endpoint",         "origin",          "instance",      "connection",
    "credential",   "env",            "revision",     "replica",       "rule-collection",  "policy-definition", "policy-assignment", "hub",
    "account",      "container",      "hostname",     "ssl",           "pool",             "node",            "user-assigned", "access-policy",
};

/// One `sign_in_params =` pair.
pub const SignInParam = struct { name: []const u8, value: []const u8 };

/// Most pairs `sign_in_params =` takes.
pub const max_sign_in_params = 8;

/// A plain variable a program is started with (`env = NAME=VALUE`).
pub const EnvVar = struct { name: []const u8, value: []const u8 };

/// Whether a variable's name says it may hold a secret: TOKEN, KEY,
/// SECRET, PASSWORD or AUTH in it, any case. Such an `env =` line is read
/// (a name says nothing sure: KEYBOARD_LAYOUT, AUTHOR); `envWarnings` and
/// harness doctor ask the owner to look, and a value that is a stored
/// secret is refused (`envHoldsSecret`).
pub fn secretLike(name: []const u8) bool {
    for ([_][]const u8{ "token", "key", "secret", "password", "auth" }) |w| {
        if (std.ascii.findIgnoreCase(name, w) != null) return true;
    }
    return false;
}

/// A line for each `env =` of `cfg` whose name looks like a secret's:
/// "SERVER: env NAME looks like it holds a secret; …\n" ("": none).
pub fn envWarnings(a: std.mem.Allocator, cfg: ServerConfig) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (cfg.env) |v| if (secretLike(v.name))
        try out.print(a, "{s}: env {s} looks like it holds a secret; if it does, store it (harness secret add NAME) and give it with secret = {s}:NAME\n", .{ cfg.name, v.name, v.name });
    return out.items;
}

/// The `env =` variable of `cfg` whose value is one of `secrets`
/// (stored secrets), or null: such a value belongs in `secret =`.
pub fn envHoldsSecret(cfg: ServerConfig, secrets: []const @import("scrub.zig").Secret) ?[]const u8 {
    for (cfg.env) |v| for (secrets) |sec| {
        if (sec.value.len > 0 and std.mem.eql(u8, v.value, sec.value)) return v.name;
    };
    return null;
}

/// Where a money tool's input holds the amount it moves.
pub const Field = union(enum) {
    /// mcp.ini does not say.
    unset,
    /// `tool:none`: the tool moves no amount (like cancelling an order).
    none,
    /// The input field's name.
    name: []const u8,
};

/// `amount =`: one field for every money tool (`amount = notional_usd`),
/// or a field per tool (`amount = place_order:notional_usd,
/// cancel_order:none`).
pub const Amount = union(enum) {
    unset,
    all: []const u8,
    each: []const ToolField,

    pub const ToolField = struct { tool: []const u8, field: Field };

    /// The field holding `tool`'s amount; `.unset` for a tool the list
    /// leaves out.
    pub fn of(am: Amount, tool: []const u8) Field {
        return switch (am) {
            .unset => .unset,
            .all => |f| .{ .name = f },
            .each => |list| for (list) |tf| {
                if (std.mem.eql(u8, tf.tool, tool)) break tf.field;
            } else .unset,
        };
    }
};

/// What is wrong with an mcp.ini line, when more can be said than that it
/// does not read. (The names are mcp.ini's own: other files' reasons share
/// `parseProblem`'s chain.)
pub fn configReason(e: anyerror) ?[]const u8 {
    return switch (e) {
        error.CommandAndUrl => "command and url exclude each other: a server is a program to start or an address to reach",
        error.TokenAndLogin => "token and login = oauth exclude each other: a server takes a stored token or a sign-in",
        error.PlainHttpUrl => "url is https, or http only to this machine (localhost, 127.0.0.1 or [::1])",
        error.BadMcpUrl => "url is the server's address, like https://mcp.example.com/mcp (no name before @, no #)",
        error.BadMcpHeader => "header = Name: value, at most 8 a server",
        error.ReservedMcpHeader => "harness sets this header itself: not Authorization (use token = or login = oauth), Host, Content-*, Mcp-*, MCP-Protocol-Version, Accept, Accept-Encoding, Connection, Transfer-Encoding, User-Agent or Last-Event-ID",
        error.SecretWithUrl => "secret = gives a program its variables; a server at a url takes token = (a stored secret) or login = oauth",
        error.UrlOnlyKey => "token, header, login, client_id, client_secret, scope, sign_in_params and redirect_port are for a server at a url (url =), not a program",
        error.SignInOnlyKey => "client_id, client_secret, scope, sign_in_params and redirect_port are for a sign-in (login = oauth)",
        error.BadRedirectPort => "redirect_port = the port the sign-in comes back to on 127.0.0.1, 1024 to 65535",
        error.ClientSecretAlone => "client_secret = the stored secret of the client client_id = names: it needs client_id",
        error.BadSignInParams => "sign_in_params = name=value&name=value (at most 8; letters, digits, . _ ~ -), none of the names harness sends itself or keeps for the token request",
        error.BadLoginValue => "login takes oauth (then: harness mcp login NAME)",
        error.BadTokenName => "token = the name of a stored secret (harness secret add NAME): a-z, 0-9, - and _",
        error.BadStartSeconds => "start_seconds = how long it has to start, 1 to 600 (default 60)",
        error.EnvWithUrl => "env = gives a program its plain variables; a server at a url takes none",
        error.BadReads => "reads = hints (the tools the server marks read-only), none, or tool names, * for any characters (get_*, list_*)",
        error.BadAlwaysAsk => "always_ask = destructive (the tools the server doesn't mark read-only or harmless), writes (every tool it doesn't mark read-only), * (every tool), or tool names with * (delete_*, *_terminate)",
        error.BadCommands => "commands = TOOL:FIELD, the tool and the input field holding its command line (run_gcloud_command:command)",
        error.BadGuest => "guest_of = a case's number (/cases) and company = the company's name go together, on a server at a url: a company's agent is no program on this machine",
        error.EnvironmentWithUrl => "environment = puts a program in a sandbox; a server at a url runs nothing on this machine (harness calls it)",
        error.BadEnvironmentName => "environment = a sandbox's name in environments.ini: a-z, 0-9, - and _, up to 32",
        error.ReservedMcpName => "own is the name of the agent's own tools (own__NAME): give the server another name",
        else => null,
    };
}

pub const ConfigError = error{
    BadConfig,
    CommandAndUrl,
    TokenAndLogin,
    PlainHttpUrl,
    BadMcpUrl,
    BadMcpHeader,
    ReservedMcpHeader,
    SecretWithUrl,
    UrlOnlyKey,
    SignInOnlyKey,
    ClientSecretAlone,
    BadSignInParams,
    BadRedirectPort,
    BadLoginValue,
    BadTokenName,
    BadStartSeconds,
    EnvWithUrl,
    BadReads,
    BadAlwaysAsk,
    BadCommands,
    BadGuest,
    EnvironmentWithUrl,
    BadEnvironmentName,
    ReservedMcpName,
    OutOfMemory,
};

/// How a server is reached and signed in to.
pub const Kind = enum {
    /// A program on stdio (`command =`).
    program,
    /// At a url with a stored token (`token =`).
    token,
    /// At a url with a sign-in (`login = oauth`).
    signin,
    /// At a url with neither.
    url,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .program => "program",
            .token => "token",
            .signin => "sign-in",
            .url => "url",
        };
    }
};

pub fn kindOf(cfg: ServerConfig) Kind {
    if (cfg.url.len == 0) return .program;
    if (cfg.login) return .signin;
    if (cfg.token.len > 0) return .token;
    return .url;
}

/// The stored secret that holds a server's sign-in: `mcp-NAME` (a server
/// name is at most 32 characters, so `buf` needs 36).
pub fn signinSecret(buf: []u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "mcp-{s}", .{name}) catch "mcp-";
}

/// Most `header =` lines a server takes.
pub const max_headers = 8;

/// `Name: value`: a header harness doesn't write itself.
fn parseHeader(value: []const u8) ConfigError!std.http.Header {
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return error.BadMcpHeader;
    const name = std.mem.trim(u8, value[0..colon], " \t");
    const v = std.mem.trim(u8, value[colon + 1 ..], " \t");
    if (name.len == 0 or v.len == 0) return error.BadMcpHeader;
    // a token's characters (RFC 9110)
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null)) return error.BadMcpHeader;
    for (v) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return error.BadMcpHeader;
    if (reservedHeader(name)) return error.ReservedMcpHeader;
    return .{ .name = name, .value = v };
}

/// The headers harness writes itself on a request to a server.
fn reservedHeader(name: []const u8) bool {
    for ([_][]const u8{ "authorization", "host", "accept", "accept-encoding", "connection", "transfer-encoding", "user-agent", "last-event-id" }) |r| {
        if (std.ascii.eqlIgnoreCase(name, r)) return true;
    }
    // Mcp-Session-Id and MCP-Protocol-Version among them
    return std.ascii.startsWithIgnoreCase(name, "content-") or std.ascii.startsWithIgnoreCase(name, "mcp-");
}

/// A server's address: http or https in url.zig's one form, https unless
/// the host is this machine, no fragment.
fn parseUrl(arena: std.mem.Allocator, value: []const u8) ConfigError![]const u8 {
    const u = url_mod.parse(arena, value) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadMcpUrl;
    if (u.fragment.len > 0 or std.mem.indexOfScalar(u8, value, '#') != null) return error.BadMcpUrl;
    if (!u.https and !isLoopback(u.host)) return error.PlainHttpUrl;
    return u.href;
}

/// localhost, 127.0.0.0/8 or [::1] (a host in url.zig's form).
pub fn isLoopback(host: []const u8) bool {
    if (std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "[::1]")) return true;
    return url_mod.isIp(host) and std.mem.startsWith(u8, host, "127.");
}

/// The lines of mcp.ini harness reads past (`ServerConfig.retired`), said
/// at start, a line a server: "shop: max_per_day, budget_per_day are no
/// longer used …"; "" when there are none.
pub fn retiredNote(a: std.mem.Allocator, cfgs: []const ServerConfig) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (cfgs) |sc| if (sc.retired.len > 0)
        try out.print(a, "{s}: {s} {s} no longer used and can be removed (money tools are asked every time, with no caps or budgets)\n", .{ sc.name, try std.mem.join(a, ", ", sc.retired), if (sc.retired.len == 1) "is" else "are" });
    return out.items;
}

/// Servers in the order they appear. Unknown keys, a server with neither
/// `command` nor `url`, bad names and the same server twice are errors;
/// a line that clashes with one before it in its section is the error
/// (so `parseProblem` names it).
pub fn parseConfig(arena: std.mem.Allocator, text: []const u8) ConfigError![]ServerConfig {
    const ls = try config.lines(arena, text);
    var out: std.ArrayList(ServerConfig) = .empty;
    var i: usize = 0;
    while (i < ls.len) {
        const name = ls[i].section;
        if (std.mem.eql(u8, name, reserved_name)) return error.ReservedMcpName;
        if (!validName(name)) return error.BadConfig;
        for (out.items) |o| if (std.mem.eql(u8, o.name, name)) return error.BadConfig;
        var cfg: ServerConfig = .{ .name = name, .command = "", .secrets = &.{}, .money = &.{} };
        var headers: std.ArrayList(std.http.Header) = .empty;
        var env_vars: std.ArrayList(EnvVar) = .empty;
        var retired: std.ArrayList([]const u8) = .empty;
        const keys = [_][]const u8{ "command", "secret", "money", "amount", "max_per_call", "max_per_day", "url", "token", "header", "login", "client_id", "scope", "env", "budget_per_day", "budget_per_month", "reads", "client_secret", "sign_in_params", "redirect_port", "own", "start_seconds", "guest_of", "company", "environment", "always_ask", "commands" };
        var seen: [keys.len]bool = @splat(false);
        while (i < ls.len and std.mem.eql(u8, ls[i].section, name)) : (i += 1) {
            const l = ls[i];
            const k = for (keys, 0..) |key, n| {
                if (std.mem.eql(u8, l.key, key)) break n;
            } else return error.BadConfig;
            // header and env are said once a line
            if (seen[k] and k != 8 and k != 12) return error.BadConfig;
            seen[k] = true;
            // keys of a server at a url, in a program's section (either way round)
            const url_keys = seen[7] or seen[8] or seen[9] or seen[10] or seen[11] or seen[16] or seen[17] or seen[18];
            switch (k) {
                0 => {
                    if (seen[6]) return error.CommandAndUrl;
                    if (url_keys) return error.UrlOnlyKey;
                    _ = splitCommand(arena, l.value) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return error.BadConfig,
                    };
                    cfg.command = l.value;
                },
                6 => {
                    if (seen[0]) return error.CommandAndUrl;
                    if (seen[1]) return error.SecretWithUrl;
                    if (seen[12]) return error.EnvWithUrl;
                    if (seen[23]) return error.EnvironmentWithUrl;
                    cfg.url = try parseUrl(arena, l.value);
                },
                7 => {
                    if (seen[0]) return error.UrlOnlyKey;
                    if (seen[9]) return error.TokenAndLogin;
                    if (!validSecretName(l.value)) return error.BadTokenName;
                    cfg.token = l.value;
                },
                8 => {
                    if (seen[0]) return error.UrlOnlyKey;
                    if (headers.items.len >= max_headers) return error.BadMcpHeader;
                    try headers.append(arena, try parseHeader(l.value));
                },
                9 => {
                    if (seen[0]) return error.UrlOnlyKey;
                    if (!std.mem.eql(u8, l.value, "oauth")) return error.BadLoginValue;
                    if (seen[7]) return error.TokenAndLogin;
                    cfg.login = true;
                },
                10, 11 => {
                    if (seen[0]) return error.UrlOnlyKey;
                    // client ids and scopes: printable, a client id one word
                    if (l.value.len == 0 or l.value.len > 512) return error.BadConfig;
                    for (l.value) |c| if (c < 0x20 or c >= 0x7f or (k == 10 and c == ' ')) return error.BadConfig;
                    if (k == 10) cfg.client_id = l.value else cfg.scope = l.value;
                },
                1 => {
                    if (seen[6]) return error.SecretWithUrl;
                    var list: std.ArrayList(EnvSecret) = .empty;
                    for (try items(arena, l.value)) |item| {
                        const colon = std.mem.indexOfScalar(u8, item, ':') orelse return error.BadConfig;
                        const env = std.mem.trim(u8, item[0..colon], " \t");
                        const sec = std.mem.trim(u8, item[colon + 1 ..], " \t");
                        if (!validEnv(env) or !validSecretName(sec)) return error.BadConfig;
                        try list.append(arena, .{ .env = env, .secret = sec });
                    }
                    cfg.secrets = list.items;
                },
                2 => {
                    const names = try items(arena, l.value);
                    for (names) |n| if (std.mem.indexOfAny(u8, n, " \t") != null) return error.BadConfig;
                    cfg.money = names;
                },
                12 => {
                    if (seen[6]) return error.EnvWithUrl;
                    const eq = std.mem.indexOfScalar(u8, l.value, '=') orelse return error.BadConfig;
                    const var_name = std.mem.trim(u8, l.value[0..eq], " \t");
                    const value = std.mem.trim(u8, l.value[eq + 1 ..], " \t");
                    if (!validEnv(var_name) or value.len == 0) return error.BadConfig;
                    try env_vars.append(arena, .{ .name = var_name, .value = value });
                },
                3 => cfg.amount = try parseAmount(arena, l.value),
                // caps and budgets of before: read past, said at start
                4, 5, 13, 14 => try retired.append(arena, keys[k]),
                15 => cfg.reads = try parseReads(arena, l.value),
                16 => {
                    if (seen[0]) return error.UrlOnlyKey;
                    if (!validSecretName(l.value)) return error.BadTokenName;
                    cfg.client_secret = l.value;
                },
                17 => {
                    if (seen[0]) return error.UrlOnlyKey;
                    cfg.sign_in_params = try parseSignInParams(arena, l.value);
                },
                18 => {
                    if (seen[0]) return error.UrlOnlyKey;
                    const p = std.fmt.parseInt(u16, l.value, 10) catch return error.BadRedirectPort;
                    if (p < 1024) return error.BadRedirectPort;
                    cfg.redirect_port = p;
                },
                19 => cfg.own = if (std.mem.eql(u8, l.value, "yes")) true else if (std.mem.eql(u8, l.value, "no")) false else return error.BadConfig,
                20 => {
                    const n = std.fmt.parseInt(u32, l.value, 10) catch return error.BadStartSeconds;
                    if (n == 0 or n > 600) return error.BadStartSeconds;
                    cfg.start_seconds = n;
                },
                21 => {
                    const n = std.fmt.parseInt(u32, l.value, 10) catch return error.BadGuest;
                    if (n == 0) return error.BadGuest;
                    cfg.guest_of = n;
                },
                22 => {
                    if (l.value.len == 0 or l.value.len > 80) return error.BadGuest;
                    for (l.value) |c| if (c < 0x20 or c == 0x7f) return error.BadGuest;
                    cfg.company = l.value;
                },
                23 => {
                    if (seen[6]) return error.EnvironmentWithUrl;
                    if (!@import("rules.zig").envName(l.value) or std.mem.eql(u8, l.value, "host")) return error.BadEnvironmentName;
                    cfg.environment = l.value;
                },
                24 => cfg.always_ask = try parseAlwaysAsk(arena, l.value),
                25 => cfg.commands = try parseCommands(arena, l.value),
                else => unreachable,
            }
        }
        if (cfg.command.len == 0 and cfg.url.len == 0) return error.BadConfig;
        // a client and scopes are a sign-in's
        if ((cfg.client_id.len > 0 or cfg.scope.len > 0 or cfg.client_secret.len > 0 or cfg.sign_in_params.len > 0 or cfg.redirect_port != 0) and !cfg.login) return error.SignInOnlyKey;
        if (cfg.client_secret.len > 0 and cfg.client_id.len == 0) return error.ClientSecretAlone;
        // a company's agent: both keys, at a url
        if ((cfg.guest_of != 0) != (cfg.company.len > 0) or (cfg.guest_of != 0 and cfg.url.len == 0)) return error.BadGuest;
        cfg.headers = headers.items;
        cfg.env = env_vars.items;
        cfg.retired = retired.items;
        // an amount names money tools: without them it is a mistake
        switch (cfg.amount) {
            .unset => {},
            .all => if (cfg.money.len == 0) return error.BadConfig,
            .each => |list| for (list) |tf| {
                for (cfg.money) |m| {
                    if (std.mem.eql(u8, m, tf.tool)) break;
                } else return error.BadConfig;
            },
        }
        try out.append(arena, cfg);
    }
    return out.items;
}

/// `sign_in_params =`: `name=value` pairs joined by `&`, plain characters
/// only (sent as they are), none a name the sign-in sets itself.
fn parseSignInParams(arena: std.mem.Allocator, value: []const u8) ConfigError![]const SignInParam {
    var out: std.ArrayList(SignInParam) = .empty;
    var it = std.mem.splitScalar(u8, value, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return error.BadSignInParams;
        const name = pair[0..eq];
        const v = pair[eq + 1 ..];
        if (name.len == 0 or name.len > 64 or v.len == 0 or v.len > 256) return error.BadSignInParams;
        for (name) |c| if (!(std.ascii.isLower(c) or c == '_')) return error.BadSignInParams;
        for (v) |c| if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "._~-", c) != null)) return error.BadSignInParams;
        for ([_][]const u8{ "response_type", "client_id", "redirect_uri", "code_challenge", "code_challenge_method", "state", "resource", "scope",
            // never in a link: they belong to the token request, or would swap the request for another
            "client_secret", "code_verifier", "code", "grant_type", "refresh_token", "client_assertion", "client_assertion_type", "request", "request_uri" }) |own| {
            if (std.mem.eql(u8, name, own)) return error.BadSignInParams;
        }
        for (out.items) |o| if (std.mem.eql(u8, o.name, name)) return error.BadSignInParams;
        if (out.items.len >= max_sign_in_params) return error.BadSignInParams;
        try out.append(arena, .{ .name = name, .value = v });
    }
    return out.items;
}

/// `always_ask =`: `destructive`, `*`, or tool names with `*`.
fn parseAlwaysAsk(arena: std.mem.Allocator, value: []const u8) ConfigError![]const []const u8 {
    const names = items(arena, value) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadAlwaysAsk;
    for (names) |n| {
        if (n.len == 0 or n.len > 128) return error.BadAlwaysAsk;
        for (n) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '*')) return error.BadAlwaysAsk;
    }
    return names;
}

/// `commands =`: `TOOL:FIELD` items.
fn parseCommands(arena: std.mem.Allocator, value: []const u8) ConfigError![]const CommandField {
    const list = items(arena, value) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadCommands;
    var out: std.ArrayList(CommandField) = .empty;
    for (list) |item| {
        const colon = std.mem.indexOfScalar(u8, item, ':') orelse return error.BadCommands;
        const tool = item[0..colon];
        const field = item[colon + 1 ..];
        if (!validToolName(tool) or field.len == 0 or field.len > 64) return error.BadCommands;
        for (field) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return error.BadCommands;
        for (out.items) |o| if (std.mem.eql(u8, o.tool, tool)) return error.BadCommands;
        try out.append(arena, .{ .tool = tool, .field = field });
    }
    return out.items;
}

/// `reads =`: `hints`, `none`, or tool names with `*` (each a tool's
/// characters and `*`).
fn parseReads(arena: std.mem.Allocator, value: []const u8) ConfigError!Reads {
    if (std.mem.eql(u8, value, "hints")) return .hints;
    if (std.mem.eql(u8, value, "none")) return .none;
    const names = items(arena, value) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadReads;
    for (names) |n| {
        if (n.len > 128) return error.BadReads;
        for (n) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '*')) return error.BadReads;
        // a lone * would make every tool a read: said as hints or names
        if (std.mem.eql(u8, n, "*")) return error.BadReads;
    }
    return .{ .names = names };
}

/// `field` alone, or `tool:field, tool:none, ...` (each tool once). A
/// field alone may not be `none`: that is said per tool.
fn parseAmount(arena: std.mem.Allocator, value: []const u8) error{ BadConfig, OutOfMemory }!Amount {
    if (std.mem.indexOfAny(u8, value, ":,") == null) {
        if (!validField(value) or std.mem.eql(u8, value, "none")) return error.BadConfig;
        return .{ .all = value };
    }
    var list: std.ArrayList(Amount.ToolField) = .empty;
    for (try items(arena, value)) |item| {
        const colon = std.mem.indexOfScalar(u8, item, ':') orelse return error.BadConfig;
        const tool = std.mem.trim(u8, item[0..colon], " \t");
        const field = std.mem.trim(u8, item[colon + 1 ..], " \t");
        if (!validToolName(tool) or !validField(field)) return error.BadConfig;
        for (list.items) |tf| if (std.mem.eql(u8, tf.tool, tool)) return error.BadConfig;
        try list.append(arena, .{ .tool = tool, .field = if (std.mem.eql(u8, field, "none")) .none else .{ .name = field } });
    }
    return .{ .each = list.items };
}

/// An input field's name in mcp.ini: no spaces, commas or colons.
fn validField(f: []const u8) bool {
    return f.len > 0 and std.mem.indexOfAny(u8, f, " \t,:") == null;
}

/// "a, b ,c" → {"a","b","c"}; an empty item is an error.
fn items(arena: std.mem.Allocator, value: []const u8) error{ BadConfig, OutOfMemory }![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |raw| {
        const item = std.mem.trim(u8, raw, " \t");
        if (item.len == 0) return error.BadConfig;
        try out.append(arena, item);
    }
    return out.items;
}

/// The name of the agent's own tools (`own__NAME`, owntools.zig): no
/// server takes it, or its tools and those would share their names.
pub const reserved_name = "own";

/// A server's name: a-z, 0-9, - and _, up to 32, no "__", not `own`.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32 or std.mem.indexOf(u8, name, "__") != null) return false;
    if (std.mem.eql(u8, name, reserved_name)) return false;
    for (name) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-')) return false;
    return true;
}

/// A stored secret's name, as `harness secret add` takes it: a-z, 0-9,
/// `-` and `_`, at most 64, not starting with `-`. So no name reaches
/// outside the secrets folder or past the Credential Manager's name.
pub fn validSecretName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '-') return false;
    for (name) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-')) return false;
    return true;
}

fn validEnv(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

/// Splits a command line on spaces and tabs; "double quotes" keep spaces
/// in an argument (no escapes inside).
pub fn splitCommand(arena: std.mem.Allocator, cmd: []const u8) error{ BadCommand, OutOfMemory }![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var in_arg = false;
    var quoted = false;
    for (cmd) |c| {
        if (quoted) {
            if (c == '"') quoted = false else try cur.append(arena, c);
            continue;
        }
        switch (c) {
            '"' => {
                quoted = true;
                in_arg = true;
            },
            ' ', '\t' => if (in_arg) {
                try args.append(arena, cur.items);
                cur = .empty;
                in_arg = false;
            },
            else => {
                try cur.append(arena, c);
                in_arg = true;
            },
        }
    }
    if (quoted) return error.BadCommand;
    if (in_arg) try args.append(arena, cur.items);
    if (args.items.len == 0 or args.items[0].len == 0) return error.BadCommand;
    return args.items;
}

// ---- servers ----

pub const Tool = struct {
    server: []const u8,
    name: []const u8,
    description: []const u8,
    schema_json: []const u8,
    /// The server marks it read-only (`annotations.readOnlyHint`, and not
    /// `destructiveHint`): the server's own word, used only with `reads =
    /// hints`.
    read_only: bool = false,
    /// The server marks it as needing a person each time
    /// (`_meta["anthropic/requiresUserInteraction"]`): then no grant and
    /// no allow rule lifts the question, whatever mcp.ini lists.
    asks: bool = false,
    /// It may destroy something, by MCP's annotations: not marked
    /// read-only and not marked `destructiveHint: false` (MCP's default
    /// for a tool that writes is destructive). Used by `always_ask =
    /// destructive`.
    destructive: bool = true,
};
pub const Result = struct {
    text: []const u8,
    is_error: bool = false,
    /// SHA-256 of the text as the server sent it (before masking).
    sha256: [32]u8 = @splat(0),
    /// The server's signature on it (`_meta["si.gweyn/signature"]`, a
    /// company agent's: cases.zig checks it); "": none.
    sig: []const u8 = "",
    /// Outside text a server inside harness read for the call ("document
    /// NAME"); a server elsewhere is marked by its name (outside.zig).
    marks: []const []const u8 = &.{},
    /// Files the result carries (embedded resources with a `blob`):
    /// harness saves them in the workspace, never in the text.
    blobs: []const Blob = &.{},
    /// The pictures among its content (said in `text` as "[image]"), up
    /// to `max_images_bytes` in all; one past that is said, not kept.
    images: []const model.Media = &.{},
};

/// Most bytes of pictures one call passes on to the model (as sent:
/// base64), about 5 MB of picture.
pub const max_images_bytes = 7 << 20;

/// A file an MCP result carries.
pub const Blob = struct {
    /// The resource's name: the end of its uri.
    name: []const u8,
    mime: []const u8,
    /// The bytes, decoded.
    data: []const u8,
};

/// Most a file in a result may be, decoded.
pub const blob_max = 12 << 20;

/// An embedded resource's file (`resource.blob`, base64), named by the end
/// of its uri; null for a text resource, or one that doesn't decode or is
/// over `blob_max`.
fn blobOf(arena: std.mem.Allocator, item: jv.Value) ?Blob {
    const res = jv.get(item, "resource") orelse return null;
    const b64 = jv.str(jv.get(res, "blob")) orelse return null;
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(b64) catch return null;
    if (n > blob_max) return null;
    const data = arena.alloc(u8, n) catch return null;
    dec.decode(data, b64) catch return null;
    const uri = jv.str(jv.get(res, "uri")) orelse "";
    var name = uri;
    if (std.mem.lastIndexOfAny(u8, name, "/:")) |i| name = name[i + 1 ..];
    return .{ .name = if (name.len > 0) name else "file", .mime = jv.str(jv.get(res, "mimeType")) orelse "application/octet-stream", .data = data };
}

/// A result's signature, when it carries one in the form cases.zig reads.
fn signatureOf(result: ?jv.Value) []const u8 {
    const s = jv.at(result, &.{ "_meta", "si.gweyn/signature" }) orelse return "";
    if (!std.mem.eql(u8, jv.str(jv.get(s, "alg")) orelse "", "ed25519")) return "";
    return jv.str(jv.get(s, "sig")) orelse "";
}

fn shaOf(text: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &out, .{});
    return out;
}

/// The end of a server's stderr, for saying why it failed to start.
pub const Diag = struct {
    buf: [2048]u8 = undefined,
    len: usize = 0,

    pub fn text(d: *const Diag) []const u8 {
        return d.buf[0..d.len];
    }
};

pub const StartOptions = struct {
    /// The folder the server runs in: one of its own, never the agent's
    /// workspace, where a file the agent wrote (an .npmrc, a module named
    /// like one the server loads, a .git/config) would become its code or
    /// settings.
    cwd: []const u8,
    path_var: []const u8,
    home: []const u8,
    /// On Windows, the system's own variables (`util.system_var_names`).
    system_vars: []const util.Var = &.{},
    /// On Linux, the desktop's display (`util.display_var_names`): a server
    /// that opens a window needs it. Not given to a server in a sandbox.
    display_vars: []const util.Var = &.{},
    /// `secret_values[i]` is the value for `cfg.secrets[i]`.
    secret_values: []const []const u8,
    start_timeout_ms: u32 = 20000,
    /// When the start must be over (awake clock, ns), spawning included;
    /// several servers started together share one. 0: `start_timeout_ms`.
    deadline_ns: i128 = 0,
    /// When start fails, the end of the server's stderr goes here.
    diag: ?*Diag = null,
    /// Set: the start ends at once (error.Stopped).
    stop: ?*std.atomic.Value(bool) = null,
    /// Where `notifications/resources/updated` goes (a trigger reads the
    /// resource again).
    updated: ?Updated = null,
    /// A server at a url: how its requests are signed (its token, or its
    /// sign-in). The process options above are not used for it.
    auth: Auth = .none,
    /// A server at a url: the first wait before its GET stream is opened
    /// again (it doubles up to a minute).
    stream_backoff_ms: u32 = 1000,
    /// A program in a sandbox (`environment =`); null: as harness runs.
    box: ?Box = null,
};

/// What a program in a sandbox is started with. Its folder (`cwd`) is the
/// sandbox's workspace, read-write whatever the environment says (it
/// never sees the agent's), and holds its home; the environment gives
/// its network, its hosts and the folders it may read.
pub const Box = struct {
    env: *const environments.Env,
    /// The data folder: never, even inside a `read =` folder.
    data: []const u8,
    owner_home: []const u8 = "",
    /// Windows: its AppContainer's name.
    profile: []const u8 = "",
    /// Where its door's connections are lines.
    log: ?*log_mod.Log = null,
};

/// Where a program of mcp.ini starts: as harness runs (no `environment
/// =`), in that sandbox, or not at all, with why.
pub const Placement = union(enum) {
    host,
    box: *const environments.Env,
    refused: []const u8,
};

pub fn placement(arena: std.mem.Allocator, io: std.Io, envs: environments.Environments, cfg: ServerConfig) !Placement {
    if (cfg.environment.len == 0 or cfg.url.len > 0) return .host;
    const e = envs.find(cfg.environment) orelse return .{ .refused = try std.fmt.allocPrint(arena, "not started: its environment {s} is not in environments.ini", .{cfg.environment}) };
    if (e.kind != .sandbox) return .{ .refused = try std.fmt.allocPrint(arena, "not started: its environment {s} is a remote; a server runs on this machine, in a sandbox or not", .{e.name}) };
    if (try sandbox.unavailable(io, arena)) |why| return .{ .refused = try std.fmt.allocPrint(arena, "not started: its environment {s} is a sandbox, and none can be made here ({s})", .{ e.name, why }) };
    return .{ .box = e };
}

/// How a server at a url signs its requests.
pub const Auth = mcp_http.Auth;

/// Told a resource the server was asked to watch changed: the server's
/// name and the resource's uri. Called on the server's reader thread (a
/// server at a url: its stream's).
pub const Updated = mcp_http.Updated;

/// Tool lists a server keeps after its start: each `list_changed` that
/// changed its tools is one.
pub const max_tool_lists = 16;

/// A tool list read again (`refreshTools`), in memory of its own.
const ToolList = struct {
    arena: std.heap.ArenaAllocator,
    tools: []Tool = &.{},

    fn destroy(l: *ToolList, gpa: std.mem.Allocator) void {
        l.arena.deinit();
        gpa.destroy(l);
    }
};

/// Whether two lists offer the same tools, in the same order.
fn sameTools(x: []const Tool, y: []const Tool) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| {
        if (!std.mem.eql(u8, p.name, q.name) or !std.mem.eql(u8, p.description, q.description) or !std.mem.eql(u8, p.schema_json, q.schema_json) or p.read_only != q.read_only or p.asks != q.asks) return false;
    }
    return true;
}

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: Io,
    arena_state: std.heap.ArenaAllocator,
    name: []const u8 = "",
    child: std.process.Child,
    /// The process (and on POSIX its group).
    pid: std.process.Child.Id,
    /// Windows: the server and all it started (see proc.zig).
    job: proc.Job = .{},
    stdin: ?Io.File,
    stdout: Io.File,
    stderr: Io.File,
    /// The list in use (`tools()`), under state_mutex: the start's (in
    /// the server's arena) or the last one `takeFreshTools` took.
    tool_list: []Tool = &.{},
    /// Lists read again and taken: each kept until the server ends (a
    /// run started before may still offer its tools), at most
    /// `max_tool_lists`; under state_mutex.
    kept_lists: std.ArrayList(*ToolList) = .empty,
    /// More changes than `max_tool_lists` were said once; the list stays
    /// as it is until the server starts anew.
    lists_full: bool = false,
    /// It offers `resources/subscribe` (its capabilities say so).
    subscribes: bool = false,
    /// Where `notifications/resources/updated` goes; set before its
    /// reader starts.
    updated: ?Updated = null,

    /// A server at a url: one request at a time (its one connection,
    /// mcp_http's `post_mutex`), waited for within the call's own time. A
    /// program's calls go at the same time: each answer is matched to its
    /// request by id (`pending`).
    call_mutex: Io.Mutex = .init,
    /// Lines written to stdin, by callers and the reader (answers to pings).
    write_mutex: Io.Mutex = .init,
    /// Guards next_id, pending, the tool lists and the stderr tail.
    state_mutex: Io.Mutex = .init,
    next_id: u64 = 1,
    /// The ids being waited for, each with its response line (gpa) once
    /// it came; an answer to an id not here (given up, or never asked) is
    /// dropped.
    pending: std.AutoHashMapUnmanaged(u64, ?[]u8) = .empty,
    err_tail: [2048]u8 = undefined,
    err_len: usize = 0,
    /// The server said its tools changed (`notifications/tools/list_changed`):
    /// `refreshTools` lists them again.
    list_changed: std.atomic.Value(bool) = .init(false),
    /// The list `refreshTools` read, until `takeFreshTools` takes it.
    fresh_tools: ?*ToolList = null,

    /// stdout closed: the server is gone.
    eof: std.atomic.Value(bool) = .init(false),
    /// stderr closed (its reader ended).
    err_eof: std.atomic.Value(bool) = .init(false),
    /// Tells the readers to stop.
    ended: std.atomic.Value(bool) = .init(false),
    th_out: ?std.Thread = null,
    th_err: ?std.Thread = null,

    /// A server at a url: reached over HTTP; then there is no process and
    /// the fields above for one are unused.
    remote: ?*mcp_http.Remote = null,

    /// A server inside harness (`startInside`): no process and no url; a
    /// call is a function. The fields for a process are unused.
    inside: ?Inside = null,

    /// A program in a sandbox with a door to the network: closed with it.
    door: ?*netproxy.Door = null,

    /// What a server inside harness does for a call. Calls may come at
    /// the same time: it keeps its own order.
    pub const Inside = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, tool: []const u8, args_json: []const u8, stop: *std.atomic.Value(bool), timeout_ms: u32) anyerror!Result,
    };

    /// A server that is part of harness itself, named `name`, offering
    /// `tool_list` (copied). Nothing is started.
    pub fn startInside(gpa: std.mem.Allocator, io: std.Io, name: []const u8, tool_list: []const Tool, inside: Inside) !*Server {
        const s = try gpa.create(Server);
        s.* = .{
            .gpa = gpa,
            .io = io,
            .arena_state = .init(gpa),
            .child = undefined,
            .pid = undefined,
            .stdin = null,
            .stdout = undefined,
            .stderr = undefined,
            .inside = inside,
        };
        errdefer {
            s.arena_state.deinit();
            gpa.destroy(s);
        }
        const a = s.arena_state.allocator();
        s.name = try a.dupe(u8, name);
        const list = try a.alloc(Tool, tool_list.len);
        for (list, tool_list) |*o, x| o.* = .{ .server = s.name, .name = try a.dupe(u8, x.name), .description = try a.dupe(u8, x.description), .schema_json = try a.dupe(u8, x.schema_json), .read_only = x.read_only };
        s.tool_list = list;
        return s;
    }

    /// Starts `cfg.command` in its own process group in `opts.cwd`, with
    /// only PATH, HOME, LANG, TERM and the named secrets in its
    /// environment (a server at a url: reaches it); then initialize,
    /// notifications/initialized and tools/list.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, cfg: ServerConfig, opts: StartOptions) !*Server {
        if (cfg.url.len > 0) return startRemote(gpa, io, cfg, opts);
        if (opts.secret_values.len != cfg.secrets.len) return error.BadSecrets;
        var tmp_state = std.heap.ArenaAllocator.init(gpa);
        defer tmp_state.deinit();
        const tmp = tmp_state.allocator();
        const argv = try splitCommand(tmp, cfg.command);
        var vars = std.process.Environ.Map.init(tmp);
        for (opts.system_vars) |v| try vars.put(v.name, v.value);
        for (opts.display_vars) |v| try vars.put(v.name, v.value);
        try vars.put("PATH", opts.path_var);
        if (opts.home.len > 0) try vars.put("HOME", opts.home);
        try vars.put("LANG", "C.UTF-8");
        try vars.put("TERM", "dumb");
        for (cfg.env) |v| try vars.put(v.name, v.value);
        for (cfg.secrets, opts.secret_values) |sec, val| try vars.put(sec.env, val);

        // Windows: in a job before it can start anything (see proc.zig);
        // spendmcp's alone is one a process may leave when it asks to (it
        // starts keygate's checkout window so: the window stays when the
        // server is stopped). Every other server's, and a sandbox's, is
        // closed to that: what it starts ends with it.
        var job = if (mayBreakAway(argv, opts.box != null)) proc.Job.createAllowingBreakaway() else proc.Job.create();
        var door: ?*netproxy.Door = null;
        var child = (if (opts.box) |box| boxed: {
            // its own folder is its workspace, read-write; the rest is the
            // environment's
            var env = box.env.*;
            env.workspace = .rw;
            var extra: std.ArrayList(util.Var) = .empty;
            for (cfg.env) |v| try extra.append(tmp, .{ .name = v.name, .value = v.value });
            for (cfg.secrets, opts.secret_values) |sec, val| try extra.append(tmp, .{ .name = sec.env, .value = val });
            var req: sandbox.Request = .{
                .env = &env,
                .command = try sandbox.commandLine(tmp, argv),
                .workspace = opts.cwd,
                .dir = opts.cwd,
                .path_var = opts.path_var,
                .system_vars = opts.system_vars,
                .owner_home = box.owner_home,
                .profile = box.profile,
                .interactive = true,
                .extra_vars = extra.items,
                .data = box.data,
                .log = box.log,
                .run_label = try std.fmt.allocPrint(tmp, "mcp {s}", .{cfg.name}),
            };
            door = sandbox.openDoor(io, gpa, req) catch |e| break :boxed e;
            req.door = door;
            break :boxed sandbox.spawnChild(io, tmp, req);
        } else std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = opts.cwd },
            .environ_map = &vars,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (is_windows) null else 0,
            .start_suspended = is_windows,
            .create_no_window = true,
        })) catch |e| {
            if (door) |d| d.close();
            job.close();
            return e;
        };
        job.adopt(&child);
        // the pipes are ours: `wait` must not close them under the readers
        const s = gpa.create(Server) catch |e| {
            killTree(child.id.?, &job);
            _ = child.wait(io) catch {};
            if (door) |d| d.close();
            job.close();
            return e;
        };
        s.* = .{
            .gpa = gpa,
            .io = io,
            .arena_state = .init(gpa),
            .child = child,
            .pid = child.id.?,
            .job = job,
            .stdin = child.stdin.?,
            .stdout = child.stdout.?,
            .stderr = child.stderr.?,
            .updated = opts.updated,
            .door = door,
        };
        s.child.stdin = null;
        s.child.stdout = null;
        s.child.stderr = null;
        errdefer {
            // it never answered: no grace for it
            s.shutdownWith(0);
            if (opts.diag) |d| {
                @memcpy(d.buf[0..s.err_len], s.err_tail[0..s.err_len]);
                d.len = s.err_len;
            }
            s.free();
        }
        s.th_out = try std.Thread.spawn(.{}, readOut, .{s});
        s.th_err = try std.Thread.spawn(.{}, readErr, .{s});
        s.name = try s.arena_state.allocator().dupe(u8, cfg.name);
        var never: std.atomic.Value(bool) = .init(false);
        try s.handshake(tmp, opts.stop orelse &never, startDeadline(io, opts));
        return s;
    }

    /// A server at a url: its session, then the same requests as a
    /// program's; with subscriptions, its GET stream.
    fn startRemote(gpa: std.mem.Allocator, io: std.Io, cfg: ServerConfig, opts: StartOptions) !*Server {
        var tmp_state = std.heap.ArenaAllocator.init(gpa);
        defer tmp_state.deinit();
        const tmp = tmp_state.allocator();
        const deadline = startDeadline(io, opts);
        const s = try gpa.create(Server);
        s.* = .{
            .gpa = gpa,
            .io = io,
            .arena_state = .init(gpa),
            .child = undefined,
            .pid = undefined,
            .stdin = null,
            .stdout = undefined,
            .stderr = undefined,
            .updated = opts.updated,
        };
        errdefer {
            if (s.remote) |r| {
                if (opts.diag) |d| {
                    const w = r.why();
                    const n = @min(w.len, d.buf.len);
                    @memcpy(d.buf[0..n], w[0..n]);
                    d.len = n;
                }
                r.end();
                r.destroy();
            }
            s.arena_state.deinit();
            gpa.destroy(s);
        }
        s.name = try s.arena_state.allocator().dupe(u8, cfg.name);
        s.remote = try mcp_http.Remote.open(gpa, io, .{
            .name = cfg.name,
            .url = cfg.url,
            .headers = cfg.headers,
            .auth = opts.auth,
            .updated = opts.updated,
            .backoff_ms = opts.stream_backoff_ms,
        });
        s.remote.?.list_changed = &s.list_changed;
        var never: std.atomic.Value(bool) = .init(false);
        // a failure said: of its kind (the start's note says the rest)
        s.handshake(tmp, opts.stop orelse &never, deadline) catch |e| return if (e == error.Said) s.remote.?.failure() else e;
        if (s.subscribes and s.updated != null) s.remote.?.startStream();
        return s;
    }

    /// When a start must be over (awake clock, ns).
    fn startDeadline(io: Io, opts: StartOptions) i128 {
        return if (opts.deadline_ns > 0) opts.deadline_ns else nowNs(io) + @as(i128, opts.start_timeout_ms) * std.time.ns_per_ms;
    }

    /// initialize, notifications/initialized and tools/list.
    fn handshake(s: *Server, tmp: std.mem.Allocator, stop: *std.atomic.Value(bool), deadline: i128) !void {
        const init_raw = try s.request(tmp, "initialize", "{\"protocolVersion\":\"" ++ protocol_version ++ "\",\"capabilities\":{},\"clientInfo\":{\"name\":\"harness\",\"version\":\"" ++ @import("build_options").version ++ "\"}}", stop, deadline);
        const init_v = jv.parse(tmp, init_raw) orelse return error.BadResponse;
        if (jv.get(init_v, "result") == null) return error.InitFailed;
        s.subscribes = jv.boolean(jv.at(init_v, &.{ "result", "capabilities", "resources", "subscribe" })) orelse false;
        if (s.remote) |r|
            try r.notify(tmp, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", stop, deadline)
        else
            try s.send(tmp, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");

        s.tool_list = try s.listTools(tmp, s.arena_state.allocator(), stop, deadline);
    }

    /// tools/list, every page (at most `max_tools`), in `a`.
    fn listTools(s: *Server, tmp: std.mem.Allocator, a: std.mem.Allocator, stop: *std.atomic.Value(bool), deadline: i128) ![]Tool {
        var list: std.ArrayList(Tool) = .empty;
        var cursor: ?[]const u8 = null;
        var pages: u32 = 0;
        while (pages < 100 and list.items.len < max_tools) : (pages += 1) {
            var params: std.ArrayList(u8) = .empty;
            try params.appendSlice(tmp, "{");
            if (cursor) |c| {
                try params.appendSlice(tmp, "\"cursor\":");
                try util.jsonString(&params, tmp, c);
            }
            try params.appendSlice(tmp, "}");
            const raw = try s.request(tmp, "tools/list", params.items, stop, deadline);
            const v = jv.parse(tmp, raw) orelse return error.BadResponse;
            const result = jv.get(v, "result") orelse return error.ListFailed;
            for (jv.arr(jv.get(result, "tools")) orelse &.{}) |tv| {
                if (list.items.len >= max_tools) break;
                const name = jv.str(jv.get(tv, "name")) orelse continue;
                if (!validToolName(name)) continue;
                const schema = if (jv.get(tv, "inputSchema")) |sch|
                    try std.json.Stringify.valueAlloc(a, sch, .{})
                else
                    "{\"type\":\"object\"}";
                try list.append(a, .{
                    .server = s.name,
                    .name = try a.dupe(u8, name),
                    .description = try a.dupe(u8, jv.str(jv.get(tv, "description")) orelse ""),
                    .schema_json = schema,
                    .read_only = (jv.boolean(jv.at(tv, &.{ "annotations", "readOnlyHint" })) orelse false) and !(jv.boolean(jv.at(tv, &.{ "annotations", "destructiveHint" })) orelse false),
                    .asks = jv.boolean(jv.at(tv, &.{ "_meta", "anthropic/requiresUserInteraction" })) orelse false,
                    .destructive = !(jv.boolean(jv.at(tv, &.{ "annotations", "readOnlyHint" })) orelse false) and (jv.boolean(jv.at(tv, &.{ "annotations", "destructiveHint" })) orelse true),
                });
            }
            const next = jv.str(jv.get(result, "nextCursor")) orelse break;
            if (next.len == 0) break;
            cursor = next;
        }
        return list.items;
    }

    /// After `notifications/tools/list_changed`: tools/list again, kept for
    /// `takeFreshTools` (the list in use changes only there). Runs on one
    /// thread at a time (the core's keeper).
    /// error.ToolsChangedTooOften once its tools changed `max_tool_lists`
    /// times: then the list stays as it is until the server starts anew.
    pub fn refreshTools(s: *Server, stop: *std.atomic.Value(bool), timeout_ms: u32) !void {
        if (s.inside != null) return;
        s.list_changed.store(false, .release);
        if (!try s.mayListAgain()) return;
        var tmp_state = std.heap.ArenaAllocator.init(s.gpa);
        defer tmp_state.deinit();
        // in memory of its own: freed when it is not taken
        const l = try s.gpa.create(ToolList);
        l.* = .{ .arena = .init(s.gpa) };
        l.tools = s.listTools(tmp_state.allocator(), l.arena.allocator(), stop, nowNs(s.io) + @as(i128, timeout_ms) * std.time.ns_per_ms) catch |e| {
            l.destroy(s.gpa);
            return e;
        };
        s.offerList(l);
    }

    /// Whether another list may be read and kept: false past
    /// `max_tool_lists`, said as error.ToolsChangedTooOften the first time.
    fn mayListAgain(s: *Server) error{ToolsChangedTooOften}!bool {
        s.state_mutex.lockUncancelable(s.io);
        defer s.state_mutex.unlock(s.io);
        if (s.kept_lists.items.len < max_tool_lists) return true;
        if (s.lists_full) return false;
        s.lists_full = true;
        return error.ToolsChangedTooOften;
    }

    /// Takes `l`, a list read again: it waits for `takeFreshTools` in
    /// place of any list waiting (never given out, so freed); the list
    /// in use read again changes nothing and is freed.
    fn offerList(s: *Server, l: *ToolList) void {
        s.state_mutex.lockUncancelable(s.io);
        defer s.state_mutex.unlock(s.io);
        if (s.fresh_tools) |w| w.destroy(s.gpa);
        s.fresh_tools = null;
        if (sameTools(l.tools, s.tool_list)) return l.destroy(s.gpa);
        s.fresh_tools = l;
    }

    /// The list `refreshTools` read, once; null when there is none new.
    /// It becomes the server's list (call where the list is read).
    pub fn takeFreshTools(s: *Server) ?[]const Tool {
        s.state_mutex.lockUncancelable(s.io);
        defer s.state_mutex.unlock(s.io);
        const got = s.fresh_tools orelse return null;
        // kept until the server ends: given out from here on
        s.kept_lists.append(s.gpa, got) catch return null;
        s.fresh_tools = null;
        s.tool_list = got.tools;
        return got.tools;
    }

    /// The list in use. It stays valid while the server lives: a list
    /// `takeFreshTools` replaced is kept, since runs may still offer its
    /// tools.
    pub fn tools(s: *Server) []const Tool {
        s.state_mutex.lockUncancelable(s.io);
        defer s.state_mutex.unlock(s.io);
        return s.tool_list;
    }

    /// tools/call. The text of all `text` content items joined by "\n"
    /// (others as "[image]", "[resource uri]" …), capped at `max_bytes`,
    /// and the pictures (`Result.images`);
    /// is_error from `isError` or a JSON-RPC error. error.Stopped when
    /// `stop` becomes true, error.Timeout after `timeout_ms`,
    /// error.ServerExited when it goes away meanwhile.
    pub fn call(s: *Server, arena: std.mem.Allocator, tool: []const u8, args_json: []const u8, stop: *std.atomic.Value(bool), timeout_ms: u32, max_bytes: usize) !Result {
        // re-encoded: no raw newlines may reach the wire
        const args = jv.parse(arena, if (args_json.len == 0) "{}" else args_json) orelse return error.BadInput;
        if (args != .object) return error.BadInput;
        if (s.inside) |x| {
            const res = try x.call(x.ctx, arena, tool, args_json, stop, timeout_ms);
            return .{ .text = cap(arena, res.text, max_bytes), .is_error = res.is_error, .sha256 = shaOf(res.text), .sig = res.sig, .marks = res.marks };
        }
        var params: std.ArrayList(u8) = .empty;
        try params.appendSlice(arena, "{\"name\":");
        try util.jsonString(&params, arena, tool);
        try params.appendSlice(arena, ",\"arguments\":");
        try params.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, args, .{}));
        try params.appendSlice(arena, "}");

        // the time counts from now, a wait for another call included
        const deadline = nowNs(s.io) + @as(i128, timeout_ms) * std.time.ns_per_ms;
        const held = try s.lockCall(stop, deadline);
        defer if (held) s.call_mutex.unlock(s.io);
        const raw = s.request(arena, "tools/call", params.items, stop, deadline) catch |e| return s.said(arena, e, max_bytes);
        const v = jv.parse(arena, raw) orelse return error.BadResponse;
        if (jv.get(v, "error")) |e| {
            const msg = jv.str(jv.get(e, "message")) orelse "";
            const code = jv.int(jv.get(e, "code")) orelse 0;
            return .{ .text = cap(arena, try s.masked(arena, try std.fmt.allocPrint(arena, "error {d}: {s}", .{ code, msg })), max_bytes), .is_error = true };
        }
        const result = jv.get(v, "result") orelse return error.BadResponse;
        var out: std.ArrayList(u8) = .empty;
        var images: std.ArrayList(model.Media) = .empty;
        var image_bytes: usize = 0;
        var blobs: std.ArrayList(Blob) = .empty;
        for (jv.arr(jv.get(result, "content")) orelse &.{}) |item| {
            if (out.items.len > 0) try out.append(arena, '\n');
            const kind = jv.str(jv.get(item, "type")) orelse "unknown";
            if (std.mem.eql(u8, kind, "text")) {
                try out.appendSlice(arena, jv.str(jv.get(item, "text")) orelse "");
            } else if (std.mem.eql(u8, kind, "image")) {
                // passed on as a picture when the model APIs take its kind
                // and it fits; else said, as before
                const mime = jv.str(jv.get(item, "mimeType")) orelse "";
                const data = jv.str(jv.get(item, "data")) orelse "";
                const fits = image_bytes + data.len <= max_images_bytes;
                if (data.len > 0 and model.imageTypeOk(mime) and fits and base64Ok(data)) {
                    image_bytes += data.len;
                    try images.append(arena, .{ .mime = try arena.dupe(u8, mime), .data = try arena.dupe(u8, data) });
                    try out.appendSlice(arena, "[image]");
                } else if (data.len > 0 and model.imageTypeOk(mime) and !fits) {
                    try out.print(arena, "[image {s}, {d} KB: too big to pass on]", .{ mime, data.len / 4 * 3 / 1024 });
                } else try out.appendSlice(arena, "[image]");
            } else if (std.mem.eql(u8, kind, "resource")) {
                const uri = jv.str(jv.at(item, &.{ "resource", "uri" })) orelse "";
                if (blobOf(arena, item)) |b| {
                    // saved by the caller; said there
                    try blobs.append(arena, b);
                    if (out.items.len > 0) out.items.len -= 1;
                    continue;
                }
                try out.print(arena, "[resource {s}]", .{uri});
            } else if (std.mem.eql(u8, kind, "resource_link")) {
                try out.print(arena, "[resource {s}]", .{jv.str(jv.get(item, "uri")) orelse ""});
            } else {
                try out.print(arena, "[{s}]", .{kind});
            }
        }
        if (out.items.len == 0) {
            if (jv.get(result, "structuredContent")) |sc| try out.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, sc, .{}));
        }
        return .{ .text = cap(arena, try s.masked(arena, out.items), max_bytes), .is_error = jv.boolean(jv.get(result, "isError")) orelse false, .images = images.items, .sha256 = shaOf(out.items), .sig = signatureOf(result), .blobs = blobs.items };
    }

    /// A server at a url: takes `call_mutex` by `deadline`, so a call
    /// waiting for another to end gets no more time than its own
    /// (error.Timeout), and a stop ends the wait at once (error.Stopped).
    /// True when it was taken; a program's calls don't wait (false).
    fn lockCall(s: *Server, stop: *std.atomic.Value(bool), deadline: i128) !bool {
        if (s.remote == null) return false;
        while (!s.call_mutex.tryLock()) {
            if (stop.load(.acquire)) return error.Stopped;
            if (nowNs(s.io) >= deadline) return error.Timeout;
            s.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return true;
    }

    /// A failure a server at a url said, as the call's error; other
    /// errors as they are.
    fn said(s: *Server, arena: std.mem.Allocator, e: anyerror, max_bytes: usize) !Result {
        if (e != error.Said) return e;
        const r = s.remote orelse return e;
        return .{ .text = cap(arena, try arena.dupe(u8, r.why()), max_bytes), .is_error = true };
    }

    /// What a server at a url answered, with its token or sign-in masked
    /// (one renewed during the call too); a program's as it is.
    fn masked(s: *Server, arena: std.mem.Allocator, text: []const u8) ![]const u8 {
        const r = s.remote orelse return text;
        return r.mask(arena, text);
    }

    /// resources/read: the text of its contents joined by "\n" (a blob as
    /// "[blob]"), capped at `max_bytes`; is_error for a JSON-RPC error.
    pub fn readResource(s: *Server, arena: std.mem.Allocator, uri: []const u8, stop: *std.atomic.Value(bool), timeout_ms: u32, max_bytes: usize) !Result {
        if (s.inside != null) return .{ .text = "error: it has no resources", .is_error = true };
        var params: std.ArrayList(u8) = .empty;
        try params.appendSlice(arena, "{\"uri\":");
        try util.jsonString(&params, arena, uri);
        try params.append(arena, '}');
        // the time counts from now, a wait for another call included
        const deadline = nowNs(s.io) + @as(i128, timeout_ms) * std.time.ns_per_ms;
        const held = try s.lockCall(stop, deadline);
        defer if (held) s.call_mutex.unlock(s.io);
        const raw = s.request(arena, "resources/read", params.items, stop, deadline) catch |e| return s.said(arena, e, max_bytes);
        const v = jv.parse(arena, raw) orelse return error.BadResponse;
        if (jv.get(v, "error")) |e| {
            const msg = jv.str(jv.get(e, "message")) orelse "";
            const code = jv.int(jv.get(e, "code")) orelse 0;
            return .{ .text = cap(arena, try s.masked(arena, try std.fmt.allocPrint(arena, "error {d}: {s}", .{ code, msg })), max_bytes), .is_error = true };
        }
        const result = jv.get(v, "result") orelse return error.BadResponse;
        var out: std.ArrayList(u8) = .empty;
        for (jv.arr(jv.get(result, "contents")) orelse &.{}) |item| {
            if (out.items.len > 0) try out.append(arena, '\n');
            try out.appendSlice(arena, jv.str(jv.get(item, "text")) orelse "[blob]");
        }
        return .{ .text = cap(arena, try s.masked(arena, out.items), max_bytes), .is_error = false };
    }

    /// resources/subscribe: the server says when `uri` changes (`updated`).
    pub fn subscribe(s: *Server, arena: std.mem.Allocator, uri: []const u8, stop: *std.atomic.Value(bool), timeout_ms: u32) !void {
        if (s.inside != null) return error.Refused;
        var params: std.ArrayList(u8) = .empty;
        try params.appendSlice(arena, "{\"uri\":");
        try util.jsonString(&params, arena, uri);
        try params.append(arena, '}');
        // the time counts from now, a wait for another call included
        const deadline = nowNs(s.io) + @as(i128, timeout_ms) * std.time.ns_per_ms;
        const held = try s.lockCall(stop, deadline);
        defer if (held) s.call_mutex.unlock(s.io);
        const raw = s.request(arena, "resources/subscribe", params.items, stop, deadline) catch |e| return if (e == error.Said) error.Refused else e;
        const v = jv.parse(arena, raw) orelse return error.BadResponse;
        if (jv.get(v, "error") != null) return error.Refused;
        // a new session subscribes again
        if (s.remote) |r| r.remember(uri);
    }

    /// False once the server closed its output (it exited or crashed);
    /// a server at a url is there until it is stopped.
    pub fn alive(s: *const Server) bool {
        if (s.remote != null or s.inside != null) return true;
        return !s.eof.load(.acquire);
    }

    /// A server at a url whose sign-in was refused since it started
    /// (`harness mcp login NAME` mends it).
    pub fn signInRefused(s: *const Server) bool {
        const r = s.remote orelse return false;
        return r.signInRefused();
    }

    /// The end of what the server wrote to stderr ("" for a server at a
    /// url).
    pub fn stderrTail(s: *Server, buf: *[2048]u8) []const u8 {
        if (s.remote != null or s.inside != null) return buf[0..0];
        s.state_mutex.lockUncancelable(s.io);
        defer s.state_mutex.unlock(s.io);
        @memcpy(buf[0..s.err_len], s.err_tail[0..s.err_len]);
        return buf[0..s.err_len];
    }

    /// Kills the server's process and its group (Windows: its job) at
    /// once; frees nothing (`deinit` still has to follow, unless the
    /// process is ending).
    pub fn kill(s: *Server) void {
        // a server at a url: its stream ends, nothing else runs here
        if (s.remote) |r| return r.stopStream();
        // inside harness: there is no process
        if (s.inside != null) return;
        killTree(s.pid, &s.job);
    }

    /// Closes stdin, gives the server a moment to exit, kills its process
    /// group, waits for it and frees everything (a server at a url: ends
    /// its stream and deletes its session).
    pub fn deinit(s: *Server) void {
        if (s.remote) |r| r.end() else if (s.inside == null) s.shutdown();
        s.free();
    }

    fn shutdown(s: *Server) void {
        s.shutdownWith(500);
    }

    /// Closes stdin: a server that reads it ends on its own.
    fn closeInput(s: *Server) void {
        s.write_mutex.lockUncancelable(s.io);
        if (s.stdin) |f| f.close(s.io);
        s.stdin = null;
        s.write_mutex.unlock(s.io);
    }

    /// Ended (its output closed), or never had a reader.
    fn outputClosed(s: *Server) bool {
        return s.eof.load(.acquire) or s.th_out == null;
    }

    /// Closes stdin, waits up to `grace_ms` for the server to end, then
    /// kills its group and waits for it.
    fn shutdownWith(s: *Server, grace_ms: u32) void {
        const io = s.io;
        s.closeInput();
        var waited: u32 = 0;
        while (!s.outputClosed() and waited < grace_ms) : (waited += 10) io.sleep(.fromMilliseconds(10), .awake) catch {};
        // the whole group (Windows: the job), so whatever it started goes too
        killTree(s.pid, &s.job);
        _ = s.child.wait(io) catch {};
        if (is_windows) s.job.kill(null) else std.posix.kill(-s.pid, .KILL) catch {};
        // what is left in both pipes (stderr says why a start failed); a
        // process that left the group and kept them open is not waited for
        waited = 0;
        while (!(s.eof.load(.acquire) and s.err_eof.load(.acquire)) and s.th_out != null and waited < 1000) : (waited += 10) io.sleep(.fromMilliseconds(10), .awake) catch {};
        s.ended.store(true, .release);
        if (s.th_out) |th| th.join();
        if (s.th_err) |th| th.join();
        s.th_out = null;
        s.th_err = null;
        s.stdout.close(io);
        s.stderr.close(io);
    }

    fn free(s: *Server) void {
        if (s.remote) |r| r.destroy();
        if (s.door) |d| d.close();
        s.job.close();
        var it = s.pending.valueIterator();
        while (it.next()) |v| if (v.*) |g| s.gpa.free(g);
        s.pending.deinit(s.gpa);
        for (s.kept_lists.items) |l| l.destroy(s.gpa);
        s.kept_lists.deinit(s.gpa);
        if (s.fresh_tools) |l| l.destroy(s.gpa);
        s.arena_state.deinit();
        s.gpa.destroy(s);
    }

    // ---- inside ----

    /// Sends a request and waits for its response line (copied to `arena`).
    fn request(s: *Server, arena: std.mem.Allocator, method: []const u8, params_json: []const u8, stop: *std.atomic.Value(bool), deadline_ns: i128) ![]const u8 {
        if (s.remote) |r| return r.request(arena, method, params_json, stop, deadline_ns);
        s.state_mutex.lockUncancelable(s.io);
        const id = s.next_id;
        s.next_id += 1;
        s.pending.put(s.gpa, id, null) catch |e| {
            s.state_mutex.unlock(s.io);
            return e;
        };
        s.state_mutex.unlock(s.io);
        defer {
            s.state_mutex.lockUncancelable(s.io);
            if (s.pending.fetchRemove(id)) |kv| if (kv.value) |g| s.gpa.free(g);
            s.state_mutex.unlock(s.io);
        }
        try s.send(arena, try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ id, method, params_json }));
        while (true) {
            // eof first: a response that came before it is still taken
            const gone = s.eof.load(.acquire);
            s.state_mutex.lockUncancelable(s.io);
            if (s.pending.get(id)) |slot| if (slot) |g| {
                defer s.state_mutex.unlock(s.io);
                return arena.dupe(u8, g);
            };
            s.state_mutex.unlock(s.io);
            if (gone) return error.ServerExited;
            if (stop.load(.acquire)) {
                s.cancel(arena, id, "stopped");
                return error.Stopped;
            }
            if (nowNs(s.io) >= deadline_ns) {
                s.cancel(arena, id, "timed out");
                return error.Timeout;
            }
            s.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    fn cancel(s: *Server, arena: std.mem.Allocator, id: u64, reason: []const u8) void {
        const msg = std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d},\"reason\":\"{s}\"}}}}", .{ id, reason }) catch return;
        s.send(arena, msg) catch {};
    }

    /// Writes one line to the server's stdin.
    fn send(s: *Server, scratch: std.mem.Allocator, line: []const u8) !void {
        const buf = try std.mem.concat(scratch, u8, &.{ line, "\n" });
        s.write_mutex.lockUncancelable(s.io);
        defer s.write_mutex.unlock(s.io);
        const f = s.stdin orelse return error.ServerExited;
        f.writeStreamingAll(s.io, buf) catch return error.ServerExited;
    }

    /// Waits until the pipe has data; false when the readers should stop.
    fn ready(s: *Server, f: Io.File) bool {
        return proc.waitReadable(s.io, f, &s.ended);
    }

    fn readOut(s: *Server) void {
        defer s.eof.store(true, .release);
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(s.gpa);
        var skipping = false;
        var chunk: [65536]u8 = undefined;
        while (s.ready(s.stdout)) {
            const got = s.stdout.readStreaming(s.io, &.{&chunk}) catch break;
            if (got == 0) break;
            var rest: []const u8 = chunk[0..got];
            while (true) {
                const nl = std.mem.indexOfScalar(u8, rest, '\n');
                const part = rest[0 .. nl orelse rest.len];
                if (!skipping) {
                    if (line.items.len + part.len > max_line) {
                        skipping = true;
                        line.clearAndFree(s.gpa);
                    } else line.appendSlice(s.gpa, part) catch {
                        skipping = true;
                        line.clearAndFree(s.gpa);
                    };
                }
                const end = nl orelse break;
                if (!skipping) s.handleLine(line.items);
                line.clearRetainingCapacity();
                skipping = false;
                rest = rest[end + 1 ..];
            }
        }
    }

    fn handleLine(s: *Server, raw: []const u8) void {
        const text = std.mem.trim(u8, raw, " \t\r");
        if (text.len == 0) return;
        var arena_state = std.heap.ArenaAllocator.init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const v = jv.parse(a, text) orelse return;
        if (v != .object) return;
        if (jv.str(jv.get(v, "method"))) |method| {
            // a request needs an answer; a notification doesn't (a
            // resource that changed is passed on)
            const idv = jv.get(v, "id") orelse {
                if (std.mem.eql(u8, method, "notifications/resources/updated")) if (s.updated) |u| if (jv.str(jv.at(v, &.{ "params", "uri" }))) |uri| u.f(u.ctx, s.name, uri);
                if (std.mem.eql(u8, method, "notifications/tools/list_changed")) s.list_changed.store(true, .release);
                return;
            };
            const id_json = std.json.Stringify.valueAlloc(a, idv, .{}) catch return;
            const reply = if (std.mem.eql(u8, method, "ping"))
                std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}", .{id_json})
            else
                std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}", .{id_json});
            s.send(a, reply catch return) catch {};
            return;
        }
        const id = jv.int(jv.get(v, "id")) orelse return;
        if (id <= 0) return;
        if (jv.get(v, "result") == null and jv.get(v, "error") == null) return;
        s.state_mutex.lockUncancelable(s.io);
        defer s.state_mutex.unlock(s.io);
        // the request waiting for it, if any still is
        if (s.pending.getPtr(@intCast(id))) |slot| if (slot.* == null) {
            slot.* = s.gpa.dupe(u8, text) catch null;
        };
    }

    fn readErr(s: *Server) void {
        defer s.err_eof.store(true, .release);
        var chunk: [4096]u8 = undefined;
        while (s.ready(s.stderr)) {
            const got = s.stderr.readStreaming(s.io, &.{&chunk}) catch break;
            if (got == 0) break;
            s.state_mutex.lockUncancelable(s.io);
            defer s.state_mutex.unlock(s.io);
            const cap_len = s.err_tail.len;
            if (got >= cap_len) {
                @memcpy(&s.err_tail, chunk[got - cap_len .. got]);
                s.err_len = cap_len;
            } else {
                const keep = @min(s.err_len, cap_len - got);
                std.mem.copyForwards(u8, s.err_tail[0..keep], s.err_tail[s.err_len - keep .. s.err_len]);
                @memcpy(s.err_tail[keep .. keep + got], chunk[0..got]);
                s.err_len = keep + got;
            }
        }
    }
};

/// Base64 as the model APIs take it: its letters, padding at the end only.
fn base64Ok(data: []const u8) bool {
    if (data.len % 4 != 0) return false;
    for (data, 0..) |c, i| {
        if (std.ascii.isAlphanumeric(c) or c == '+' or c == '/') continue;
        if (c == '=' and i + 2 >= data.len) continue;
        return false;
    }
    return true;
}

/// Names a model API accepts as (part of) a tool name.
fn validToolName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    return true;
}

/// Stops servers, each with its group (Windows: its job), and frees them: all are told
/// together (their stdin closed) and share one grace, so stopping many
/// takes no longer than stopping one. Servers at a url end their streams
/// and sessions meanwhile, each on a thread of its own.
pub fn stopAll(servers: []const *Server) void {
    if (servers.len == 0) return;
    const io = servers[0].io;
    var ends: [64]?std.Thread = @splat(null);
    for (servers, 0..) |srv, i| if (srv.remote) |r| {
        if (i < ends.len) ends[i] = std.Thread.spawn(.{}, mcp_http.Remote.end, .{r}) catch null;
        if (i >= ends.len or ends[i] == null) r.end();
    };
    for (servers) |srv| srv.closeInput();
    const until = nowNs(io) + 500 * std.time.ns_per_ms;
    while (nowNs(io) < until) {
        var open = false;
        for (servers) |srv| if (!srv.outputClosed()) {
            open = true;
            break;
        };
        if (!open) break;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    for (servers) |srv| if (srv.remote == null and srv.inside == null) srv.shutdownWith(0);
    for (ends) |th| if (th) |x| x.join();
    for (servers) |srv| srv.free();
}

/// The process group on POSIX; the job on Windows (the process alone
/// when it has none).
fn killTree(id: std.process.Child.Id, job: *const proc.Job) void {
    if (is_windows) {
        job.kill(id);
    } else {
        std.posix.kill(-id, .KILL) catch {};
        std.posix.kill(id, .KILL) catch {};
    }
}

fn nowNs(io: Io) i128 {
    return Io.Clock.awake.now(io).nanoseconds;
}

fn cap(arena: std.mem.Allocator, s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    return std.fmt.allocPrint(arena, "{s}\n[output cut at {d} bytes of {d}]", .{ util.cut(s, max), max, s.len }) catch util.cut(s, max);
}

// ---- tests ----

const t = std.testing;

/// Whether a server started with `argv` gets a job a process may leave
/// (Windows): spendmcp's, outside a sandbox, only.
pub fn mayBreakAway(argv: []const []const u8, boxed: bool) bool {
    return !boxed and spend.spendmcpAt(argv) != null;
}

test "only_spendmcps_job_lets_a_process_leave_it" {
    try std.testing.expect(mayBreakAway(&.{"spendmcp"}, false));
    try std.testing.expect(mayBreakAway(&.{ "C:\\tools\\spendmcp.exe", "--state", "s", "serve" }, false));
    try std.testing.expect(mayBreakAway(&.{ "npx", "-y", "spendmcp@1", "serve" }, false));
    // in a sandbox: closed
    try std.testing.expect(!mayBreakAway(&.{"spendmcp"}, true));
    // any other server: closed, a desktop's, a launcher's, a look-alike
    for ([_][]const []const u8{ &.{"kvmmcp"}, &.{ "npx", "-y", "@acme/notes-mcp" }, &.{ "node", "server.js" }, &.{"spendmcpx"}, &.{"my-spendmcp"} }) |argv| try std.testing.expect(!mayBreakAway(argv, false));
    // spendmcp in another server's argument: closed too
    try std.testing.expect(!mayBreakAway(&.{ "kvmmcp", "--log", "C:\\logs\\spendmcp\\kv.log" }, false));
    try std.testing.expect(!mayBreakAway(&.{ "sh", "-c", "kvmmcp --log /var/spendmcp/kv.log" }, false));
    try std.testing.expect(mayBreakAway(&.{ "cmd", "/c", "spendmcp.exe serve" }, false));
}

test "parse_config_reads_servers_secrets_and_money_tools" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text =
        \\; servers
        \\[github]
        \\command = npx -y @modelcontextprotocol/server-github
        \\secret = GITHUB_PERSONAL_ACCESS_TOKEN:github   ; env var : stored secret name
        \\
        \\[broker-1]
        \\command = "/opt/my broker/bin/mcp" --mode "live trading"
        \\secret = API_KEY:broker, API_SECRET : broker_secret
        \\money = place_order, cancel_order              ; tools that move money
        \\amount = notional_usd
    ;
    const servers = try parseConfig(a, text);
    try t.expectEqual(2, servers.len);
    try t.expectEqualStrings("github", servers[0].name);
    try t.expectEqualStrings("npx -y @modelcontextprotocol/server-github", servers[0].command);
    try t.expectEqual(1, servers[0].secrets.len);
    try t.expectEqualStrings("GITHUB_PERSONAL_ACCESS_TOKEN", servers[0].secrets[0].env);
    try t.expectEqualStrings("github", servers[0].secrets[0].secret);
    try t.expectEqual(0, servers[0].money.len);
    try t.expect(servers[0].amount == .unset);
    const b = servers[1];
    try t.expectEqualStrings("broker-1", b.name);
    try t.expectEqual(2, b.secrets.len);
    try t.expectEqualStrings("API_SECRET", b.secrets[1].env);
    try t.expectEqualStrings("broker_secret", b.secrets[1].secret);
    try t.expectEqual(2, b.money.len);
    try t.expectEqualStrings("place_order", b.money[0]);
    try t.expectEqualStrings("cancel_order", b.money[1]);
    try t.expectEqualStrings("notional_usd", b.amount.of("place_order").name);
    const argv = try splitCommand(a, b.command);
    try t.expectEqual(3, argv.len);
    try t.expectEqualStrings("/opt/my broker/bin/mcp", argv[0]);
    try t.expectEqualStrings("--mode", argv[1]);
    try t.expectEqualStrings("live trading", argv[2]);
    try t.expectEqual(0, (try parseConfig(a, "; nothing\n")).len);
}

test "parse_config_refuses_bad_lines" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bad = [_][]const u8{
        "command = x\n", // outside a section
        "[Git Hub]\ncommand = x\n", // bad name
        "[abcdefghijabcdefghijabcdefghijabc]\ncommand = x\n", // 33 chars
        "[a]\nsecret = X:y\n", // no command
        "[a]\ncommand = x\ncolour = red\n", // unknown key
        "[a]\ncommand = x\ncommand = y\n", // twice
        "[a]\ncommand = x\nsecret = NOCOLON\n",
        "[a]\ncommand = x\nsecret = :name\n",
        "[a]\ncommand = x\nsecret = BAD-ENV:name\n",
        "[a]\ncommand = x\nmoney = a,,b\n",
        "[a]\ncommand = \"unterminated\n",
        "[a]\ncommand = x\n[a]\ncommand = y\n", // same server twice
        "[a]\njust words\n",
        "[a__b]\ncommand = x\n", // a__b's tool c and a's tool b__c would both be a__b__c
    };
    for (bad) |text| {
        if (parseConfig(a, text)) |_| {
            std.debug.print("accepted: {s}\n", .{text});
            return error.TestUnexpectedResult;
        } else |e| try t.expectEqual(error.BadConfig, e);
    }
}

test "parse_config_takes_the_amount_field_per_tool" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // README's example, as written there
    const servers = try parseConfig(a,
        \\[broker]
        \\command = /opt/broker-mcp/server
        \\secret = BROKER_KEY:broker
        \\money = place_order, cancel_order              ; tools that move money
        \\amount = place_order:notional_usd, cancel_order:none   ; or one field for all: amount = notional_usd
    );
    try t.expectEqual(1, servers.len);
    const am = servers[0].amount;
    try t.expectEqualStrings("notional_usd", am.of("place_order").name);
    try t.expect(am.of("cancel_order") == .none);
    try t.expect(am.of("other_tool") == .unset);
    // one field for all money tools
    const one = try parseConfig(a, "[b]\ncommand = x\nmoney = p, q\namount = notional_usd\n");
    try t.expectEqualStrings("notional_usd", one[0].amount.of("q").name);
    try t.expect((try parseConfig(a, "[b]\ncommand = x\nmoney = p\n"))[0].amount == .unset);
    const bad = [_][]const u8{
        "[b]\ncommand = x\nmoney = p\namount = p:\n",
        "[b]\ncommand = x\nmoney = p\namount = :usd\n",
        "[b]\ncommand = x\nmoney = p\namount = p:usd:eur\n",
        "[b]\ncommand = x\nmoney = p\namount = p:usd, p:none\n", // the same tool twice
        "[b]\ncommand = x\nmoney = p, q\namount = p:usd,, q:none\n",
        "[b]\ncommand = x\nmoney = p\namount = q:usd\n", // not a money tool: a typo
        "[b]\ncommand = x\namount = usd\n", // an amount without money tools
        "[b]\ncommand = x\nmoney = p\namount = none\n", // none is said per tool
        "[b]\ncommand = x\nmoney = p\namount = notional usd\n",
    };
    for (bad) |text| {
        if (parseConfig(a, text)) |_| {
            std.debug.print("accepted: {s}\n", .{text});
            return error.TestUnexpectedResult;
        } else |e| try t.expectEqual(error.BadConfig, e);
    }
}

test "caps_and_budgets_of_before_are_read_past_and_said" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // whatever their value, and with or without money tools
    const servers = try parseConfig(a, "[b]\ncommand = x\nmoney = p\namount = usd\nmax_per_call = 100\nmax_per_day = none   ; no cap\nbudget_per_day = 0\n[c]\ncommand = y\nbudget_per_month = lots\n[d]\ncommand = z\nmoney = q\n");
    try t.expectEqual(3, servers.len);
    try t.expectEqualStrings("usd", servers[0].amount.of("p").name);
    try t.expectEqualStrings(
        "b: max_per_call, max_per_day, budget_per_day are no longer used and can be removed (money tools are asked every time, with no caps or budgets)\n" ++
            "c: budget_per_month is no longer used and can be removed (money tools are asked every time, with no caps or budgets)\n",
        try retiredNote(a, servers),
    );
    try t.expectEqualStrings("", try retiredNote(a, servers[2..]));
    // the same key twice is still a mistake
    try t.expectError(error.BadConfig, parseConfig(a, "[b]\ncommand = x\nmax_per_day = 1\nmax_per_day = 2\n"));
}

test "parse_config_takes_only_secret_names_the_store_can_hold" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // the names `harness secret add` takes: a-z, 0-9, - and _, at most 64
    const longest: [64]u8 = @splat('s');
    const ok = try parseConfig(a, "[a]\ncommand = x\nsecret = K:" ++ longest ++ ", L:my_key-2\n");
    try t.expectEqualStrings(&longest, ok[0].secrets[0].secret);
    const bad = [_][]const u8{
        "[a]\ncommand = x\nsecret = K:../config.ini\n", // a file outside the secrets folder
        "[a]\ncommand = x\nsecret = K:sub/name\n",
        "[a]\ncommand = x\nsecret = K:..\n",
        "[a]\ncommand = x\nsecret = K:Upper\n", // never stored under that name
        "[a]\ncommand = x\nsecret = K:-flag\n",
        "[a]\ncommand = x\nsecret = K:" ++ longest ++ "s\n", // too long for the Credential Manager's name
        "[a]\ncommand = x\nsecret = K:na\\me\n",
    };
    for (bad) |text| {
        if (parseConfig(a, text)) |_| {
            std.debug.print("accepted: {s}\n", .{text});
            return error.TestUnexpectedResult;
        } else |e| try t.expectEqual(error.BadConfig, e);
    }
}

test "parse_config_reads_servers_at_a_url" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // the spec's two examples, as written there, and two more
    const servers = try parseConfig(a,
        \\[github]
        \\url = https://api.githubcopilot.com/mcp/
        \\token = github                 ; a stored secret, sent as Authorization: Bearer
        \\header = X-MCP-Toolsets: issues,pull_requests   ; repeatable
        \\
        \\[atlassian]
        \\url = https://mcp.atlassian.com/v1/mcp
        \\login = oauth                  ; sign in once: harness mcp login atlassian
        \\
        \\[local]
        \\url = http://127.0.0.1:8931/mcp
        \\money = pay
        \\amount = usd
        \\
        \\[corp]
        \\url = https://mcp.corp.example/mcp
        \\login = oauth
        \\client_id = harness-desktop
        \\client_secret = corp-client
        \\sign_in_params = access_type=offline&prompt=consent
        \\redirect_port = 53682
        \\scope = read write
        \\header = X-Team: tools
        \\header = X-Region: eu
    );
    try t.expectEqual(4, servers.len);
    const gh = servers[0];
    try t.expectEqualStrings("https://api.githubcopilot.com/mcp/", gh.url);
    try t.expectEqualStrings("", gh.command);
    try t.expectEqualStrings("github", gh.token);
    try t.expectEqual(1, gh.headers.len);
    try t.expectEqualStrings("X-MCP-Toolsets", gh.headers[0].name);
    try t.expectEqualStrings("issues,pull_requests", gh.headers[0].value);
    try t.expectEqual(Kind.token, kindOf(gh));
    try t.expect(servers[1].login);
    try t.expectEqual(Kind.signin, kindOf(servers[1]));
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("mcp-atlassian", signinSecret(&buf, "atlassian"));
    // http to this machine; the money keys as for a program
    const local = servers[2];
    try t.expectEqual(Kind.url, kindOf(local));
    try t.expectEqualStrings("pay", local.money[0]);
    try t.expectEqualStrings("usd", local.amount.of("pay").name);
    const corp = servers[3];
    try t.expectEqualStrings("harness-desktop", corp.client_id);
    try t.expectEqualStrings("read write", corp.scope);
    try t.expectEqualStrings("corp-client", corp.client_secret);
    try t.expectEqual(2, corp.sign_in_params.len);
    try t.expectEqualStrings("access_type", corp.sign_in_params[0].name);
    try t.expectEqualStrings("consent", corp.sign_in_params[1].value);
    try t.expectEqual(53682, corp.redirect_port);
    try t.expectEqual(0, servers[1].redirect_port);
    try t.expectEqual(2, corp.headers.len);
    try t.expectEqualStrings("X-Region", corp.headers[1].name);
    try t.expectEqualStrings("eu", corp.headers[1].value);
    // a program is still a program
    try t.expectEqual(Kind.program, kindOf((try parseConfig(a, "[p]\ncommand = x\n"))[0]));
    for ([_][]const u8{ "http://localhost:3000/mcp", "http://[::1]:3000/mcp", "http://127.0.0.2/mcp", "HTTPS://MCP.Example.com/x?team=1" }) |u| {
        const one = try parseConfig(a, try std.fmt.allocPrint(a, "[s]\nurl = {s}\n", .{u}));
        try t.expectEqual(Kind.url, kindOf(one[0]));
    }
}

test "parse_config_refuses_bad_remote_lines" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const nine = "header = A: 1\nheader = B: 2\nheader = C: 3\nheader = D: 4\nheader = E: 5\nheader = F: 6\nheader = G: 7\nheader = H: 8\nheader = I: 9\n";
    for ([_]struct { []const u8, anyerror }{
        .{ "[a]\nurl = ftp://h.example/mcp\n", error.BadMcpUrl },
        .{ "[a]\nurl = https://h.example/mcp#part\n", error.BadMcpUrl },
        .{ "[a]\nurl = https://user@h.example/mcp\n", error.BadMcpUrl },
        .{ "[a]\nurl = http://10.0.0.5/mcp\n", error.PlainHttpUrl },
        .{ "[a]\nurl = http://localhost.example.com/mcp\n", error.PlainHttpUrl },
        .{ "[a]\nurl = https://h.example/mcp\nsecret = K:gh\n", error.SecretWithUrl },
        .{ "[a]\nsecret = K:gh\nurl = https://h.example/mcp\n", error.SecretWithUrl },
        .{ "[a]\ncommand = x\ntoken = gh\n", error.UrlOnlyKey },
        .{ "[a]\ntoken = gh\ncommand = x\n", error.UrlOnlyKey },
        .{ "[a]\ncommand = x\nheader = X-A: b\n", error.UrlOnlyKey },
        .{ "[a]\ncommand = x\nlogin = oauth\n", error.UrlOnlyKey },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = yes\n", error.BadLoginValue },
        .{ "[a]\nurl = https://h.example/mcp\nclient_id = c1\n", error.SignInOnlyKey },
        .{ "[a]\nurl = https://h.example/mcp\nscope = read\n", error.SignInOnlyKey },
        .{ "[a]\nurl = https://h.example/mcp\nsign_in_params = a=b\n", error.SignInOnlyKey },
        .{ "[a]\ncommand = x\nclient_secret = c\n", error.UrlOnlyKey },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nclient_secret = c\n", error.ClientSecretAlone },
        .{ "[a]\ncommand = /bin/agent\nguest_of = 1\ncompany = Co\n", error.BadGuest },
        .{ "[a]\nurl = https://h.example/mcp\nguest_of = 1\n", error.BadGuest },
        .{ "[a]\nurl = https://h.example/mcp\ncompany = Co\n", error.BadGuest },
        .{ "[a]\nurl = https://h.example/mcp\nguest_of = 0\ncompany = Co\n", error.BadGuest },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nclient_id = c1\nclient_secret = ../x\n", error.BadTokenName },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nsign_in_params = access_type\n", error.BadSignInParams },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nsign_in_params = scope=everything\n", error.BadSignInParams },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nsign_in_params = a=b&a=c\n", error.BadSignInParams },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nsign_in_params = client_secret=abc\n", error.BadSignInParams },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nsign_in_params = code_verifier=abc\n", error.BadSignInParams },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nsign_in_params = request_uri=abc\n", error.BadSignInParams },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nsign_in_params = a=b c\n", error.BadSignInParams },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nsign_in_params = a=%26\n", error.BadSignInParams },
        .{ "[a]\nurl = https://h.example/mcp\nredirect_port = 53682\n", error.SignInOnlyKey },
        .{ "[a]\ncommand = x\nredirect_port = 53682\n", error.UrlOnlyKey },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nredirect_port = 80\n", error.BadRedirectPort },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nredirect_port = 70000\n", error.BadRedirectPort },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nredirect_port = 8080x\n", error.BadRedirectPort },
        .{ "[a]\nurl = https://h.example/mcp\ntoken = Bad Name\n", error.BadTokenName },
        .{ "[a]\nurl = https://h.example/mcp\ntoken = ../config.ini\n", error.BadTokenName },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\ntoken = gh\n", error.TokenAndLogin },
        .{ "[a]\nurl = https://h.example/mcp\nheader = NoColon\n", error.BadMcpHeader },
        .{ "[a]\nurl = https://h.example/mcp\nheader = : v\n", error.BadMcpHeader },
        .{ "[a]\nurl = https://h.example/mcp\nheader = Bad Name: v\n", error.BadMcpHeader },
        .{ "[a]\nurl = https://h.example/mcp\nheader = X-Empty:\n", error.BadMcpHeader },
        .{ "[a]\nurl = https://h.example/mcp\n" ++ nine, error.BadMcpHeader },
        .{ "[a]\nurl = https://h.example/mcp\nheader = host: evil.example\n", error.ReservedMcpHeader },
        .{ "[a]\nurl = https://h.example/mcp\nheader = Content-Type: text/plain\n", error.ReservedMcpHeader },
        .{ "[a]\nurl = https://h.example/mcp\nheader = Mcp-Session-Id: s1\n", error.ReservedMcpHeader },
        .{ "[a]\nurl = https://h.example/mcp\nheader = MCP-Protocol-Version: 2024-11-05\n", error.ReservedMcpHeader },
        .{ "[a]\nurl = https://h.example/mcp\nheader = Accept: */*\n", error.ReservedMcpHeader },
        .{ "[a]\nurl = https://h.example/mcp\nheader = User-Agent: x\n", error.ReservedMcpHeader },
        .{ "[a]\nurl = https://h.example/mcp\nheader = Connection: close\n", error.ReservedMcpHeader },
        .{ "[a]\nurl = https://h.example/mcp\nurl = https://h.example/x\n", error.BadConfig },
        .{ "[a]\nurl = https://h.example/mcp\ntoken = a1\ntoken = b2\n", error.BadConfig },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nclient_id = has space\n", error.BadConfig },
        .{ "[a]\nurl = https://h.example/mcp\nlogin = oauth\nscope = \n", error.BadConfig },
    }) |c| {
        if (parseConfig(a, c[0])) |_| {
            std.debug.print("accepted: {s}\n", .{c[0]});
            return error.TestUnexpectedResult;
        } else |e| {
            if (e != c[1]) std.debug.print("{s}: {s}, not {s}\n", .{ c[0], @errorName(e), @errorName(c[1]) });
            try t.expectEqual(c[1], e);
        }
        // each says what is wrong
        if (c[1] != error.BadConfig) try t.expect(configReason(c[1]) != null);
    }
}

test "bad_mcp_ini_sections_name_their_line" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const parseProblem = @import("core.zig").parseProblem;
    for ([_][2][]const u8{
        // command and url
        .{ "[a]\ncommand = x\nurl = https://mcp.example.com/mcp\n", "mcp.ini line 3 has an error: url = https://mcp.example.com/mcp (command and url exclude each other" },
        // token and login
        .{ "; remote\n[a]\nurl = https://mcp.example.com/mcp\ntoken = gh\nlogin = oauth\n", "mcp.ini line 5 has an error: login = oauth (token and login = oauth exclude each other" },
        // http to a host that is not this machine
        .{ "[ok]\nurl = http://127.0.0.1:9/mcp\n[a]\nurl = http://mcp.example.com/mcp\n", "mcp.ini line 4 has an error: url = http://mcp.example.com/mcp (url is https, or http only to this machine" },
        // a header harness sets itself
        .{ "[a]\nurl = https://mcp.example.com/mcp\nheader = X-Toolsets: issues\nheader = Authorization: Bearer sk-live-4417aa\n", "mcp.ini line 4 has an error: header = Authorization: … (harness sets this header itself" },
        // a pasted token, not a stored secret's name: never said back
        .{ "[a]\nurl = https://mcp.example.com/mcp\ntoken = sk-live-4417aa_AbC\n", "mcp.ini line 3 has an error: token = … (token = the name of a stored secret" },
        // a program's variable with its value pasted in
        .{ "[a]\ncommand = x\nenv = api-key=sk-live-4417aa\n", "mcp.ini line 3 has an error: env = api-key= …" },
        // the agent's own tools' name (own__NAME)
        .{ "[own]\ncommand = x\n", "mcp.ini line 2 has an error: command = x (own is the name of the agent's own tools (own__NAME): give the server another name" },
    }) |c| {
        const why = (try parseProblem(a, "mcp.ini", c[0], parseConfig)) orelse return error.TestUnexpectedResult;
        if (!std.mem.startsWith(u8, why, c[1])) std.debug.print("said: {s}\n", .{why});
        try t.expect(std.mem.startsWith(u8, why, c[1]));
        // a header's value is never said back (it may be a token)
        try t.expect(std.mem.indexOf(u8, why, "sk-live-4417aa") == null);
    }
    // the header line says what to use instead
    const auth = (try parseProblem(a, "mcp.ini", "[a]\nurl = https://mcp.example.com/mcp\nheader = Authorization: Bearer x\n", parseConfig)).?;
    try t.expect(std.mem.indexOf(u8, auth, "token =") != null);
}

const fake_path = if (@import("builtin").is_test) @import("build_options").fake_path else "";

const Fx = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    ws: []const u8,
    fake: []const u8,
    stop: std.atomic.Value(bool) = .init(false),

    fn init(f: *Fx) !void {
        f.arena_state = .init(t.allocator);
        f.tmp = t.tmpDir(.{});
        f.stop = .init(false);
        try f.tmp.dir.createDirPath(t.io, "ws");
        f.ws = try f.tmp.dir.realPathFileAlloc(t.io, "ws", f.arena_state.allocator());
        // the build gives it relative to the build folder; servers start in ws
        f.fake = try Io.Dir.cwd().realPathFileAlloc(t.io, fake_path, f.arena_state.allocator());
    }

    fn deinit(f: *Fx) void {
        f.tmp.cleanup();
        f.arena_state.deinit();
    }

    fn a(f: *Fx) std.mem.Allocator {
        return f.arena_state.allocator();
    }

    fn startWith(f: *Fx, command: []const u8, secrets: []const EnvSecret, values: []const []const u8) !*Server {
        return Server.start(t.allocator, t.io, .{ .name = "fake", .command = command, .secrets = secrets, .money = &.{} }, .{
            .cwd = f.ws,
            .path_var = "/usr/bin:/bin",
            .home = "/home/tester",
            .secret_values = values,
            .start_timeout_ms = 10000,
        });
    }

    fn start(f: *Fx) !*Server {
        return f.startWith(try std.fmt.allocPrint(f.a(), "\"{s}\" --mcp", .{f.fake}), &.{}, &.{});
    }

    fn call(f: *Fx, s: *Server, tool: []const u8, args: []const u8, timeout_ms: u32) !Result {
        return s.call(f.a(), tool, args, &f.stop, timeout_ms, 4096);
    }
};

fn nowMs() i64 {
    return @intCast(@divFloor(Io.Clock.awake.now(t.io).nanoseconds, std.time.ns_per_ms));
}

test "a_program_with_an_environment_starts_in_its_sandbox" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.a();
    if (try sandbox.unavailable(t.io, a)) |_| return error.SkipZigTest;
    // a data folder, the server's own folder in it, and the owner's file
    try f.tmp.dir.createDirPath(t.io, "data/state/mcp/fake");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "data/rules", .data = "allow shell *\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "owner.txt", .data = "the owner's own\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "data/state/mcp/fake/mine.txt", .data = "its own file\n" });
    const root = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
    const data = try std.fs.path.join(a, &.{ root, "data" });
    const dir = try std.fs.path.join(a, &.{ data, "state", "mcp", "fake" });
    // its program's folder may be read (and, as `read = ~` would, the folder holding the data folder)
    const env: environments.Env = .{ .name = "box", .line = 1, .kind = .sandbox, .read = &.{ std.fs.path.dirname(f.fake).?, root } };
    const s = try Server.start(t.allocator, t.io, .{ .name = "fake", .command = try std.fmt.allocPrint(a, "\"{s}\" --mcp", .{f.fake}), .secrets = &.{.{ .env = "FAKE_SECRET", .secret = "fake" }}, .money = &.{}, .env = &.{.{ .name = "PLAIN", .value = "plain value" }} }, .{
        .cwd = dir,
        .path_var = "/usr/bin:/bin",
        .home = "/home/tester",
        .secret_values = &.{"s3cret-value"},
        .start_timeout_ms = 10000,
        .box = .{ .env = &env, .data = data },
    });
    defer s.deinit();
    try t.expectEqual(3, s.tools().len);
    // its secrets and variables reach it; its home is its own
    try expectContains((try f.call(s, "echo", "{\"text\":\"env\"}", 5000)).text, "s3cret-value");
    try expectContains((try f.call(s, "echo", "{\"text\":\"env:PLAIN\"}", 5000)).text, "plain value");
    const home = (try f.call(s, "echo", "{\"text\":\"env:HOME\"}", 5000)).text;
    try expectContains(home, if (builtin.os.tag == .linux) sandbox.linux_home else "state/mcp/fake/home");
    // its folder, yes; the data folder around it, no, even inside a read folder
    try expectContains((try f.call(s, "echo", "{\"text\":\"file:mine.txt\"}", 5000)).text, "its own file");
    const rules = (try f.call(s, "echo", try std.fmt.allocPrint(a, "{{\"text\":\"read:{s}/rules\"}}", .{data}), 5000)).text;
    try expectContains(rules, "not read");
    // a folder the environment lets it read
    try expectContains((try f.call(s, "echo", try std.fmt.allocPrint(a, "{{\"text\":\"read:{s}/owner.txt\"}}", .{root}), 5000)).text, "the owner's own");
}

fn expectContains(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("expected {s} in:\n{s}\n", .{ part, text });
        return error.TestExpectedEqual;
    }
}

test "environment_is_for_programs_and_names_a_sandbox" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = try parseConfig(a, "[w]\ncommand = /opt/w/server\nenvironment = box\n");
    try t.expectEqualStrings("box", ok[0].environment);
    try t.expectError(error.EnvironmentWithUrl, parseConfig(a, "[w]\nurl = https://mcp.example.com/mcp\nenvironment = box\n"));
    try t.expectError(error.EnvironmentWithUrl, parseConfig(a, "[w]\nenvironment = box\nurl = https://mcp.example.com/mcp\n"));
    try t.expectError(error.BadEnvironmentName, parseConfig(a, "[w]\ncommand = x\nenvironment = Box!\n"));
    try t.expectError(error.BadEnvironmentName, parseConfig(a, "[w]\ncommand = x\nenvironment = host\n"));
    try t.expect(configReason(error.EnvironmentWithUrl) != null);
    // where it starts: as harness, in the sandbox, or not with why
    const envs = try environments.parse(a, "[box]\nkind = sandbox\n[far]\nkind = remote\nhost = h\n");
    try t.expect(try placement(a, t.io, envs, .{ .name = "w", .command = "x", .secrets = &.{}, .money = &.{} }) == .host);
    const gone = try placement(a, t.io, envs, .{ .name = "w", .command = "x", .secrets = &.{}, .money = &.{}, .environment = "nobox" });
    try expectContains(gone.refused, "its environment nobox is not in environments.ini");
    const far = try placement(a, t.io, envs, .{ .name = "w", .command = "x", .secrets = &.{}, .money = &.{}, .environment = "far" });
    try expectContains(far.refused, "is a remote");
    if (try sandbox.unavailable(t.io, a) == null) {
        const p = try placement(a, t.io, envs, .{ .name = "w", .command = "x", .secrets = &.{}, .money = &.{}, .environment = "box" });
        try t.expectEqualStrings("box", p.box.name);
    }
}

test "start_lists_the_tools_with_their_schemas" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const s = try f.start();
    defer s.deinit();
    try t.expect(s.alive());
    const ts = s.tools();
    try t.expectEqual(3, ts.len);
    try t.expectEqualStrings("echo", ts[0].name);
    try t.expectEqualStrings("fail", ts[1].name);
    try t.expectEqualStrings("sleep", ts[2].name);
    try t.expectEqualStrings("fake", ts[0].server);
    try t.expectEqualStrings("Echo text back.", ts[0].description);
    try t.expectEqualStrings("{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}", ts[0].schema_json);
    // the server's own marks: read-only, unless it also says destructive
    try t.expect(ts[0].read_only);
    try t.expect(!ts[1].read_only);
    try t.expect(!ts[2].read_only);
}

test "reads_names_the_tools_that_only_read" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfgs = try parseConfig(a,
        \\[none]
        \\url = https://a.example/mcp
        \\[hinted]
        \\url = https://b.example/mcp
        \\reads = hints
        \\[named]
        \\command = srv --mcp
        \\reads = get_*, list_issues
        \\[off]
        \\url = https://c.example/mcp
        \\reads = none
        \\
    );
    const marked: Tool = .{ .server = "x", .name = "create_issue", .description = "", .schema_json = "{}", .read_only = true };
    const get: Tool = .{ .server = "x", .name = "get_file", .description = "", .schema_json = "{}" };
    const list: Tool = .{ .server = "x", .name = "list_issues", .description = "", .schema_json = "{}" };
    try t.expect(!isRead(cfgs[0], marked));
    try t.expect(isRead(cfgs[1], marked));
    try t.expect(!isRead(cfgs[1], get));
    try t.expect(isRead(cfgs[2], get));
    try t.expect(isRead(cfgs[2], list));
    try t.expect(!isRead(cfgs[2], marked));
    try t.expect(!isRead(cfgs[3], marked));
    for ([_][]const u8{ "reads = *", "reads = a b", "reads = ", "reads = list_*,", "reads = a/b" }) |line| {
        const text = try std.fmt.allocPrint(a, "[s]\nurl = https://a.example/mcp\n{s}\n", .{line});
        try t.expect(std.meta.isError(parseConfig(a, text)));
    }
    try t.expectError(error.BadReads, parseConfig(a, "[s]\nurl = https://a.example/mcp\nreads = *\n"));
    // own = yes marks a server of the owner's own; no by default
    try t.expect(!cfgs[1].own);
    try t.expect((try parseConfig(a, "[notes]\ncommand = notes --mcp\nreads = hints\nown = yes\n"))[0].own);
    try t.expect(std.meta.isError(parseConfig(a, "[notes]\ncommand = notes --mcp\nown = maybe\n")));
}

test "call_returns_text_and_errors_and_skips_notifications" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const s = try f.start();
    defer s.deinit();
    const r = try f.call(s, "echo", "{\"text\":\"hello\\nworld\"}", 5000);
    try t.expect(!r.is_error);
    try t.expectEqualStrings("hello\nworld", r.text);
    const bad = try f.call(s, "fail", "{}", 5000);
    try t.expect(bad.is_error);
    try t.expectEqualStrings("it failed", bad.text);
    // the server's ping request (sent with a notification before the tool list) was answered
    try t.expectEqualStrings("yes", (try f.call(s, "echo", "{\"text\":\"pinged\"}", 5000)).text);
    try t.expectEqualStrings("one\n[image]\n[resource file:///x.txt]\ntwo", (try f.call(s, "echo", "{\"text\":\"mixed\"}", 5000)).text);
    // a file in the result comes apart from its text, decoded
    const withfile = try f.call(s, "echo", "{\"text\":\"blob\"}", 5000);
    try t.expectEqualStrings("Attachment 1 of mail 7: umowa.pdf", withfile.text);
    try t.expectEqual(1, withfile.blobs.len);
    try t.expectEqualStrings("umowa.pdf", withfile.blobs[0].name);
    try t.expectEqualStrings("application/pdf", withfile.blobs[0].mime);
    try t.expectEqualStrings("%PDF-1.4 hi", withfile.blobs[0].data);
    const capped = try s.call(f.a(), "echo", "{\"text\":\"0123456789\"}", &f.stop, 5000, 4);
    try t.expect(std.mem.startsWith(u8, capped.text, "0123\n[output cut at 4 bytes of 10]"));
    try t.expectError(error.BadInput, f.call(s, "echo", "not json", 5000));
    try t.expect(s.alive());
}

test "the_secret_and_home_reach_the_server_and_nothing_else" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const cmd = try std.fmt.allocPrint(f.a(), "{s} --mcp", .{f.fake});
    const s = try f.startWith(cmd, &.{.{ .env = "FAKE_SECRET", .secret = "fake" }}, &.{"s3cr3t-value"});
    defer s.deinit();
    const r = try f.call(s, "echo", "{\"text\":\"env\"}", 5000);
    try t.expectEqualStrings("secret=s3cr3t-value home=/home/tester user=", r.text);
}

test "system_vars_reach_the_server" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const cmd = try std.fmt.allocPrint(f.a(), "\"{s}\" --mcp", .{f.fake});
    const s = try Server.start(t.allocator, t.io, .{ .name = "fake", .command = cmd, .secrets = &.{}, .money = &.{} }, .{
        .cwd = f.ws,
        .path_var = "/usr/bin:/bin",
        .home = "/home/tester",
        .system_vars = &.{.{ .name = "USER", .value = "from-the-system" }},
        .secret_values = &.{},
        .start_timeout_ms = 10000,
    });
    defer s.deinit();
    const r = try f.call(s, "echo", "{\"text\":\"env\"}", 5000);
    try t.expectEqualStrings("secret= home=/home/tester user=from-the-system", r.text);
}

test "display_vars_reach_the_server" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const cmd = try std.fmt.allocPrint(f.a(), "\"{s}\" --mcp", .{f.fake});
    const s = try Server.start(t.allocator, t.io, .{ .name = "fake", .command = cmd, .secrets = &.{}, .money = &.{} }, .{
        .cwd = f.ws,
        .path_var = "/usr/bin:/bin",
        .home = "/home/tester",
        .display_vars = &.{ .{ .name = "DISPLAY", .value = ":7" }, .{ .name = "XAUTHORITY", .value = "/run/user/1000/xauth" } },
        .secret_values = &.{},
        .start_timeout_ms = 10000,
    });
    defer s.deinit();
    try t.expectEqualStrings(":7", (try f.call(s, "echo", "{\"text\":\"env:DISPLAY\"}", 5000)).text);
    try t.expectEqualStrings("/run/user/1000/xauth", (try f.call(s, "echo", "{\"text\":\"env:XAUTHORITY\"}", 5000)).text);
}

fn stopLater(flag: *std.atomic.Value(bool)) void {
    t.io.sleep(.fromMilliseconds(300), .awake) catch {};
    flag.store(true, .release);
}

test "stop_ends_a_call_quickly" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const s = try f.start();
    defer s.deinit();
    const th = try std.Thread.spawn(.{}, stopLater, .{&f.stop});
    defer th.join();
    const t0 = nowMs();
    try t.expectError(error.Stopped, f.call(s, "sleep", "{\"ms\":10000}", 30000));
    try t.expect(nowMs() - t0 < 1000);
}

/// Holds the server with a 2 s call, on its own arena.
fn holdServer(s: *Server, stop: *std.atomic.Value(bool)) void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    _ = s.call(arena.allocator(), "sleep", "{\"ms\":2000}", stop, 10000, 4096) catch {};
}

test "a_call_waiting_for_another_gets_no_more_than_its_own_time" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const s = try f.start();
    defer s.deinit();
    var hold_stop: std.atomic.Value(bool) = .init(false);
    const th = try std.Thread.spawn(.{}, holdServer, .{ s, &hold_stop });
    defer th.join();
    t.io.sleep(.fromMilliseconds(150), .awake) catch {};
    // the sleep holds the server: this call has 300 ms in all, waiting included
    var t0 = nowMs();
    try t.expectError(error.Timeout, f.call(s, "echo", "{\"text\":\"x\"}", 300));
    var took = nowMs() - t0;
    if (took >= 1200) {
        std.debug.print("the waiting call took {d} ms (300 ms allowed)\n", .{took});
        return error.TestUnexpectedResult;
    }
    // and a stop ends the wait at once
    f.stop.store(true, .release);
    t0 = nowMs();
    try t.expectError(error.Stopped, f.call(s, "echo", "{\"text\":\"x\"}", 5000));
    took = nowMs() - t0;
    if (took >= 500) {
        std.debug.print("the stopped call took {d} ms\n", .{took});
        return error.TestUnexpectedResult;
    }
}

const Apart = struct {
    f: *Fx,
    s: *Server,
    got: ?Result = null,

    fn run(p: *Apart) void {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        var never: std.atomic.Value(bool) = .init(false);
        const r = p.s.call(arena.allocator(), "sleep", "{\"ms\":1500,\"apart\":true}", &never, 10000, 4096) catch return;
        p.got = .{ .text = p.f.a().dupe(u8, r.text) catch return, .is_error = r.is_error };
    }
};

test "a_programs_calls_go_at_once_each_answer_to_its_own_call" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const s = try f.start();
    defer s.deinit();
    var p: Apart = .{ .f = &f, .s = s };
    const th = try std.Thread.spawn(.{}, Apart.run, .{&p});
    t.io.sleep(.fromMilliseconds(150), .awake) catch {};
    // the long call is still waiting: this one isn't held behind it
    const t0 = nowMs();
    try t.expectEqualStrings("mine", (try f.call(s, "echo", "{\"text\":\"mine\"}", 5000)).text);
    const took = nowMs() - t0;
    th.join();
    if (took >= 1000) {
        std.debug.print("the second call took {d} ms: it waited for the first\n", .{took});
        return error.TestUnexpectedResult;
    }
    try t.expectEqualStrings("slept apart", p.got.?.text);
}

test "a_server_that_says_its_tools_changed_is_listed_again" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const s = try f.start();
    defer s.deinit();
    try t.expectEqual(3, s.tools().len);
    try t.expect(s.takeFreshTools() == null);
    try t.expectEqualStrings("more", (try f.call(s, "echo", "{\"text\":\"more\"}", 5000)).text);
    // the notification came before the answer
    try t.expect(s.list_changed.load(.acquire));
    try s.refreshTools(&f.stop, 5000);
    try t.expect(!s.list_changed.load(.acquire));
    // the list in use changes only when it is taken
    try t.expectEqual(3, s.tools().len);
    const fresh = s.takeFreshTools().?;
    try t.expectEqual(4, fresh.len);
    try t.expectEqualStrings("shout", s.tools()[3].name);
    try t.expect(s.tools()[3].read_only);
    try t.expect(s.takeFreshTools() == null);
    // listed again with nothing changed: nothing new to take, nothing more kept
    try s.refreshTools(&f.stop, 5000);
    try t.expect(s.takeFreshTools() == null);
    try t.expectEqual(4, s.tools().len);
}

/// A list of `n` tools `t0` … in memory of its own, as `refreshTools` makes one.
fn testList(n: usize) !*ToolList {
    const l = try t.allocator.create(ToolList);
    l.* = .{ .arena = .init(t.allocator) };
    const a = l.arena.allocator();
    const list = try a.alloc(Tool, n);
    for (list, 0..) |*x, i| x.* = .{ .server = "here", .name = try std.fmt.allocPrint(a, "t{d}", .{i}), .description = "", .schema_json = "{}" };
    l.tools = list;
    return l;
}

test "tool_lists_read_again_are_bounded_and_old_ones_stay_readable" {
    const Nothing = struct {
        fn call(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: *std.atomic.Value(bool), _: u32) anyerror!Result {
            return .{ .text = "" };
        }
    };
    var ctx: u8 = 0;
    const s = try Server.startInside(t.allocator, t.io, "here", &.{.{ .server = "", .name = "t0", .description = "", .schema_json = "{}" }}, .{ .ctx = &ctx, .call = Nothing.call });
    defer s.deinit();
    // the list in use again: nothing to take
    s.offerList(try testList(1));
    try t.expect(s.takeFreshTools() == null);
    // a list waiting, then another before it was taken: the newer one
    s.offerList(try testList(5));
    s.offerList(try testList(2));
    try t.expectEqual(2, s.takeFreshTools().?.len);
    const first = s.tools();
    // each change kept (runs may still offer its tools) up to the cap
    var n: usize = 3;
    while (s.kept_lists.items.len < max_tool_lists) : (n += 1) {
        try t.expect(try s.mayListAgain());
        s.offerList(try testList(n));
        try t.expectEqual(n, s.takeFreshTools().?.len);
    }
    // past it: said once, then quietly not listed again until it starts anew
    try t.expectError(error.ToolsChangedTooOften, s.mayListAgain());
    try t.expect(!try s.mayListAgain());
    try t.expectEqual(n - 1, s.tools().len);
    // a list given out before is still there to read
    try t.expectEqual(2, first.len);
    try t.expectEqualStrings("t1", first[1].name);
}


test "pictures_are_passed_on_up_to_their_cap" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const s = try f.start();
    defer s.deinit();
    const r = try f.call(s, "echo", "{\"text\":\"picture\"}", 5000);
    try t.expectEqualStrings("a dot\n[image]", r.text);
    try t.expectEqual(1, r.images.len);
    try t.expectEqualStrings("image/png", r.images[0].mime);
    try t.expectEqualStrings(@import("fake_mcp.zig").dot_png, r.images[0].data);
    // one too big is said, not passed on
    const big = try f.call(s, "echo", "{\"text\":\"big picture\"}", 10000);
    try t.expectEqualStrings("[image image/jpeg, 6144 KB: too big to pass on]", big.text);
    try t.expectEqual(0, big.images.len);
    // one that isn't base64 is said as before
    try t.expect(!base64Ok("AAA"));
    try t.expect(!base64Ok("A=AA"));
    try t.expect(base64Ok("AA=="));
}

test "after_a_timeout_the_next_call_gets_its_own_answer" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const s = try f.start();
    defer s.deinit();
    const t0 = nowMs();
    try t.expectError(error.Timeout, f.call(s, "sleep", "{\"ms\":800}", 200));
    try t.expect(nowMs() - t0 < 700);
    // the server answers "slept" for the old call first; that must be dropped
    const r = try f.call(s, "echo", "{\"text\":\"mine\"}", 5000);
    try t.expectEqualStrings("mine", r.text);
}

test "a_start_ends_by_its_deadline_counted_from_before_the_spawn" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const t0 = nowMs();
    // up after a second: past a deadline 0.4 s from before it was spawned
    const r = Server.start(t.allocator, t.io, .{ .name = "late", .command = try std.fmt.allocPrint(f.a(), "/bin/sh -c \"sleep 1; exec '{s}' --mcp\"", .{f.fake}), .secrets = &.{}, .money = &.{} }, .{
        .cwd = f.ws,
        .path_var = "/usr/bin:/bin",
        .home = "/home/tester",
        .secret_values = &.{},
        .deadline_ns = Io.Clock.awake.now(t.io).nanoseconds + 400 * std.time.ns_per_ms,
    });
    if (r) |srv| {
        srv.deinit();
        return error.TestUnexpectedResult;
    } else |e| try t.expectEqual(error.Timeout, e);
    try t.expect(nowMs() - t0 < 900);
}

test "a_server_that_never_started_is_ended_at_once" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const t0 = nowMs();
    // never answers, and a closed input doesn't end it: no grace for it
    const r = Server.start(t.allocator, t.io, .{ .name = "mute", .command = "/bin/sh -c \"exec sleep 30\"", .secrets = &.{}, .money = &.{} }, .{
        .cwd = f.ws,
        .path_var = "/usr/bin:/bin",
        .home = "/home/tester",
        .secret_values = &.{},
        .deadline_ns = Io.Clock.awake.now(t.io).nanoseconds + 200 * std.time.ns_per_ms,
    });
    if (r) |srv| {
        srv.deinit();
        return error.TestUnexpectedResult;
    } else |e| try t.expectEqual(error.Timeout, e);
    const took = nowMs() - t0;
    if (took >= 500) std.debug.print("a start that timed out after 200 ms took {d} ms\n", .{took});
    try t.expect(took < 500);
}

test "servers_are_stopped_together" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    // each keeps its output open after its input closes: each waits out
    // the grace, so one after another three would take three of them
    var list: [3]*Server = undefined;
    for (&list) |*s| s.* = try f.startWith(try std.fmt.allocPrint(f.a(), "/bin/sh -c \"'{s}' --mcp; exec sleep 30\"", .{f.fake}), &.{}, &.{});
    const t0 = nowMs();
    stopAll(&list);
    const took = nowMs() - t0;
    if (took >= 1100) std.debug.print("stopping three servers took {d} ms\n", .{took});
    try t.expect(took < 1100);
}

test "deinit_leaves_no_process_behind" {
    if (is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    // the shell leaves a background child in the group, then becomes the server
    const cmd = try std.fmt.allocPrint(f.a(), "/bin/sh -c \"sleep 30 & exec {s} --mcp\"", .{f.fake});
    const s = try f.startWith(cmd, &.{}, &.{});
    const pid = s.pid;
    try std.posix.kill(-pid, @fromBackingInt(@intCast(0)));
    s.deinit();
    var tries: u32 = 0;
    while (tries < 50) : (tries += 1) {
        std.posix.kill(-pid, @fromBackingInt(@intCast(0))) catch |e| {
            try t.expectEqual(error.ProcessNotFound, e);
            return;
        };
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    return error.TestUnexpectedResult;
}

test "deinit_leaves_no_process_behind_windows" {
    if (!is_windows) return error.SkipZigTest;
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    // cmd starts a background child that holds the server's pipes and
    // leaves a mark if it lives two seconds, then runs the server
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/bg.cmd", .data = "@ping -n 3 127.0.0.1 >nul\r\n@echo alive> left.txt\r\n" });
    const cmd = try std.fmt.allocPrint(f.a(), "cmd /c start /b cmd /c bg.cmd & \"{s}\" --mcp", .{f.fake});
    const s = try Server.start(t.allocator, t.io, .{ .name = "fake", .command = cmd, .secrets = &.{}, .money = &.{} }, .{
        .cwd = f.ws,
        .path_var = try proc.systemDir(f.a()),
        .home = "",
        .secret_values = &.{},
        .start_timeout_ms = 10000,
    });
    try t.expect(s.alive());
    const t0 = nowMs();
    s.deinit();
    try t.expect(nowMs() - t0 < 2000);
    // what it started went with it: no mark, even well after
    t.io.sleep(.fromMilliseconds(3000), .awake) catch {};
    try t.expectError(error.FileNotFound, f.tmp.dir.statFile(t.io, "ws/left.txt", .{}));
}

test "a_missing_or_broken_command_fails_to_start_with_its_stderr" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    if (f.startWith("sub/nonexistent-mcp-server --x", &.{}, &.{})) |s| {
        s.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    if (f.startWith("./nonexistent-mcp-server --x", &.{}, &.{})) |s| {
        s.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    if (f.startWith("/nonexistent/mcp-server --x", &.{}, &.{})) |s| {
        s.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    if (is_windows) return;
    var diag: Diag = .{};
    const t0 = nowMs();
    const r = Server.start(t.allocator, t.io, .{ .name = "x", .command = "/bin/sh -c \"echo broken >&2; exit 3\"", .secrets = &.{}, .money = &.{} }, .{
        .cwd = f.ws,
        .path_var = "/usr/bin:/bin",
        .home = "",
        .secret_values = &.{},
        .start_timeout_ms = 5000,
        .diag = &diag,
    });
    try t.expectError(error.ServerExited, r);
    try t.expect(nowMs() - t0 < 3000);
    try t.expect(std.mem.indexOf(u8, diag.text(), "broken") != null);
}

/// What `Server.updated` was told, for the tests.
const Updates = struct {
    n: std.atomic.Value(u32) = .init(0),
    buf: [64]u8 = undefined,
    len: usize = 0,

    fn note(ctx: *anyopaque, server: []const u8, uri: []const u8) void {
        const u: *Updates = @ptrCast(@alignCast(ctx));
        _ = server;
        const n = @min(uri.len, u.buf.len);
        @memcpy(u.buf[0..n], uri[0..n]);
        u.len = n;
        _ = u.n.fetchAdd(1, .release);
    }
};

test "resources_are_read_and_updates_passed_on" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "ws/res.txt", .data = "version one" });
    var ups: Updates = .{};
    const s = try Server.start(t.allocator, t.io, .{ .name = "fake", .command = try std.fmt.allocPrint(f.a(), "\"{s}\" --mcp", .{f.fake}), .secrets = &.{}, .money = &.{} }, .{
        .cwd = f.ws,
        .path_var = "/usr/bin:/bin",
        .home = "/home/tester",
        .secret_values = &.{},
        .start_timeout_ms = 10000,
        .updated = .{ .ctx = &ups, .f = Updates.note },
    });
    defer s.deinit();
    try t.expect(s.subscribes);
    const r = try s.readResource(f.a(), "fake://res.txt", &f.stop, 5000, 4096);
    try t.expect(!r.is_error);
    try t.expectEqualStrings("version one", r.text);
    try t.expect((try s.readResource(f.a(), "fake://none.txt", &f.stop, 5000, 4096)).is_error);
    try s.subscribe(f.a(), "fake://res.txt", &f.stop, 5000);
    // the server says it changed: passed on, not dropped
    try t.expectEqualStrings("notified", (try f.call(s, "echo", "{\"text\":\"notify:fake://res.txt\"}", 5000)).text);
    var waited: u32 = 0;
    while (ups.n.load(.acquire) == 0 and waited < 3000) : (waited += 20) t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    try t.expectEqual(1, ups.n.load(.acquire));
    try t.expectEqualStrings("fake://res.txt", ups.buf[0..ups.len]);
    // the stand-in's echo reads a file of its folder
    try t.expectEqualStrings("version one", (try f.call(s, "echo", "{\"text\":\"file:res.txt\"}", 5000)).text);
}

test "a_server_inside_harness_is_a_function_and_no_process" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Echo = struct {
        calls: u32 = 0,
        fn call(ctx: *anyopaque, ar: std.mem.Allocator, tool: []const u8, args_json: []const u8, stop: *std.atomic.Value(bool), timeout_ms: u32) anyerror!Result {
            _ = stop;
            _ = timeout_ms;
            const x: *@This() = @ptrCast(@alignCast(ctx));
            x.calls += 1;
            if (std.mem.eql(u8, tool, "fail")) return error.Timeout;
            return .{ .text = try std.fmt.allocPrint(ar, "{s} {s}", .{ tool, args_json }), .is_error = std.mem.eql(u8, tool, "bad") };
        }
    };
    var echo: Echo = .{};
    const s = try Server.startInside(t.allocator, t.io, "here", &.{.{ .server = "", .name = "announce", .description = "Says it.", .schema_json = "{\"type\":\"object\"}" }}, .{ .ctx = &echo, .call = Echo.call });
    try t.expectEqualStrings("here", s.name);
    try t.expectEqual(1, s.tools().len);
    try t.expectEqualStrings("announce", s.tools()[0].name);
    try t.expectEqualStrings("here", s.tools()[0].server);
    var stop: std.atomic.Value(bool) = .init(false);
    const ok = try s.call(a, "announce", "{\"message\":\"hi\"}", &stop, 1000, 1 << 16);
    try t.expectEqualStrings("announce {\"message\":\"hi\"}", ok.text);
    try t.expect(!ok.is_error);
    try t.expect((try s.call(a, "bad", "{}", &stop, 1000, 1 << 16)).is_error);
    try t.expectError(error.Timeout, s.call(a, "fail", "{}", &stop, 1000, 1 << 16));
    // input that is no object never reaches it
    try t.expectError(error.BadInput, s.call(a, "announce", "[1]", &stop, 1000, 1 << 16));
    try t.expectEqual(3, echo.calls);
    // nothing of a process: it is there, has no resources, and ends without a wait
    try t.expect(s.alive());
    try t.expect(!s.signInRefused());
    var tail: [2048]u8 = undefined;
    try t.expectEqual(0, s.stderrTail(&tail).len);
    try t.expect((try s.readResource(a, "x://y", &stop, 1000, 1 << 16)).is_error);
    try t.expectError(error.Refused, s.subscribe(a, "x://y", &stop, 1000));
    s.kill();
    s.deinit();
    // stopped with the others
    const again = try Server.startInside(t.allocator, t.io, "here", &.{}, .{ .ctx = &echo, .call = Echo.call });
    stopAll(&.{again});
}

test "env_lines_give_a_program_plain_values" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const servers = try parseConfig(a, "[a]\ncommand = x\nenv = LOG_LEVEL=info\nenv = REGION = eu=west   ; a comment\n");
    try t.expectEqual(2, servers[0].env.len);
    try t.expectEqualStrings("LOG_LEVEL", servers[0].env[0].name);
    try t.expectEqualStrings("info", servers[0].env[0].value);
    try t.expectEqualStrings("REGION", servers[0].env[1].name);
    try t.expectEqualStrings("eu=west", servers[0].env[1].value);
    // a name that says it may hold a secret reads, and is pointed out
    try t.expectEqualStrings("", try envWarnings(a, servers[0]));
    for ([_][]const u8{ "GITHUB_TOKEN", "api_key", "MY_SECRET", "DB_PASSWORD", "AUTH_HEADER" }) |name| {
        const got = try parseConfig(a, try std.fmt.allocPrint(a, "[a]\ncommand = x\nenv = {s}=v\n", .{name}));
        try t.expectEqualStrings(try std.fmt.allocPrint(a, "a: env {s} looks like it holds a secret; if it does, store it (harness secret add NAME) and give it with secret = {s}:NAME\n", .{ name, name }), try envWarnings(a, got[0]));
    }
    // a program's, not a server at a url's (either way round)
    try t.expectError(error.EnvWithUrl, parseConfig(a, "[a]\nurl = https://x.example/mcp\nenv = A=b\n"));
    try t.expectError(error.EnvWithUrl, parseConfig(a, "[a]\nenv = A=b\nurl = https://x.example/mcp\n"));
    for ([_][]const u8{ "env = =x", "env = A", "env = 1A=x", "env = A-B=x", "env = A=" }) |line| {
        try t.expectError(error.BadConfig, parseConfig(a, try std.fmt.allocPrint(a, "[a]\ncommand = x\n{s}\n", .{line})));
    }
    // and the program has them
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const s = try Server.start(t.allocator, t.io, .{ .name = "fake", .command = try std.fmt.allocPrint(f.a(), "\"{s}\" --mcp", .{f.fake}), .secrets = &.{}, .money = &.{}, .env = &.{.{ .name = "FAKE_PLAIN", .value = "eu-west" }} }, .{
        .cwd = f.ws,
        .path_var = "/usr/bin:/bin",
        .home = "/home/tester",
        .secret_values = &.{},
        .start_timeout_ms = 10000,
    });
    defer s.deinit();
    const r = try f.call(s, "echo", "{\"text\":\"env:FAKE_PLAIN\"}", 5000);
    try t.expectEqualStrings("eu-west", r.text);
}

test "an_env_value_equal_to_a_stored_secret_is_named" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const servers = try parseConfig(a, "[a]\ncommand = x\nenv = LOG_LEVEL=info\nenv = REGION=sk-fixture-stored-0001\n");
    const stored = [_]@import("scrub.zig").Secret{.{ .name = "github", .value = "sk-fixture-stored-0001" }};
    try t.expectEqualStrings("REGION", envHoldsSecret(servers[0], &stored).?);
    try t.expect(envHoldsSecret(servers[0], &.{}) == null);
}

test "a_company_agent_is_a_server_at_a_url_attached_to_a_case" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cfgs = try parseConfig(arena.allocator(), "[transferco]\nurl = https://agent.transferco.example/mcp\nguest_of = 3\ncompany = TransferCo\nreads = status\n");
    try std.testing.expectEqual(@as(u32, 3), cfgs[0].guest_of);
    try std.testing.expectEqualStrings("TransferCo", cfgs[0].company);
    try std.testing.expect(configReason(error.BadGuest) != null);
}
