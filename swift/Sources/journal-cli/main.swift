// journal-cli — read and write Apple Journal entries straight from its Core Data store.
//
// Store: ~/Library/Group Containers/group.com.apple.moments/Library/moments.sqlite
// ("moments" is Journal's internal codename.) Requires Full Disk Access.
import Foundation

let HELP = """
USAGE: journal-cli [--db PATH] <command> [options]
       journal-cli --version

Read and write Apple Journal entries from the local Core Data store.

READ
  list      [--limit N] [--since D] [--until D] [--include-empty] [--full] [--json]
  show      <id> [--json]
  search    <query> [--limit N] [--full] [--json]
  export    --dir DIR [--format md|json]
  stats
  journals  [--json]
  deleted   [--json]
  doctor

WRITE (guarded: --live required against the real store; auto-backup first)
  write     [--title T] [--body B] [--body-file F] [--body-rtf F] [--date D] [--bookmark]
            [--markdown]
            [--media PATH...] [--live-photo IMAGE VIDEO] [--no-resize]
            [--photos-link] [--link URL] [--link-title T]
            [--lat N --lon N] [--place P] [--city C] [--location-presentation small|large]
            [--add-location "LAT,LON,NAME"]...
            [--journal NAME]... [--live]
  edit      <id> [--title T] [--body B] [--body-file F] [--body-rtf F] [--date D]
            [--bookmark | --no-bookmark] [--add-media PATH...] [--no-resize]
            [--photos-link] [--add-link URL] [--link-title T]
            [--lat N --lon N] [--place P] [--city C] [--location-presentation small|large]
            [--add-location "LAT,LON,NAME"]...
            [--clear-location]
            [--remove-media ID...] [--remove-all-media]
            [--journal NAME]... | [--add-journal NAME]... [--remove-journal NAME]...
            [--force] [--live]
  delete    <id> [--hard] [--force] [--live]
  restore   <id> [--live]
  empty     [--force] [--live]
  repair-locations [--to small|large] [--live]
            restore map assets that journal-cli 1.2.0 wrote with
            --location-presentation off (Journal reads those as no location)
  sync-journals [--journal NAME]
            audit Mac-local memberships and print the native sync repair steps
  sandbox   --dir DIR [--from DB]      copy the store somewhere safe for testing
  render    [--body B | --body-file F | stdin] [--plain | --inline]
            render Markdown to RTF (or plain text) on stdout; writes nothing

  --markdown renders the body (and de-escapes the title) as Markdown into
  Journal's rich text: headings and **bold** become real formatting rather
  than literal syntax. --body-rtf F stores a prepared RTF file verbatim.

  `--` ends the options: `search -- --db` searches for the text "--db".

  Every mutating command also takes --dry-run (print the plan, write nothing)
  and --accept-risk (one-time risk acknowledgment; see the README warning).
"""

var argv = Array(CommandLine.arguments.dropFirst())

let boolFlags: Set<String> = ["--json", "--full", "--include-empty", "--bookmark",
                              "--dry-run", "--accept-risk", "--markdown", "--plain", "--inline",
                              "--no-bookmark", "--live", "--hard", "--force",
                              "--clear-location", "--remove-all-media",
                              "--photos-link", "--no-resize"]
let valueFlags: Set<String> = ["--limit", "--since", "--until", "--dir", "--format",
                               "--title", "--body", "--body-file", "--body-rtf", "--date",
                               "--lat", "--lon", "--place", "--city", "--location-presentation", "--add-location",
                               // Journal membership is many-to-many, so these repeat. They
                               // stay value flags (one name per flag) rather than list flags,
                               // which would swallow a following positional entry id.
                               "--journal", "--add-journal", "--remove-journal",
                               "--link", "--link-title", "--add-link", "--from", "--to"]
let listFlags: Set<String> = ["--media", "--add-media", "--live-photo", "--remove-media"]

// global --db (also honored via $JOURNAL_DB). Accepted before or after the
// command, but never as the value of another option: `render --body --db`
// renders the literal text "--db". Only value flags take the next token; a list
// flag's values already stop at the next "--" token, as Args does.
var dbScan = 0
while dbScan < argv.count {
    let tok = argv[dbScan]
    if tok == "--" { break }                 // after `--` everything is positional
    if tok == "--db" {
        guard dbScan + 1 < argv.count else { die("--db needs a value") }
        DB_PATH = (argv[dbScan + 1] as NSString).expandingTildeInPath
        // Leave a boundary where it was: deleting it outright would glue a
        // list option's values to the positional after it
        // (`--remove-media 5 --db X 42` must still end the list before 42).
        argv.replaceSubrange(dbScan...(dbScan + 1), with: [ARG_BOUNDARY])
        dbScan += 1
    } else if valueFlags.contains(tok) {
        dbScan += 2
    } else {
        dbScan += 1
    }
}

// A boundary before the command marks nothing: `--db X list` is just `list`.
while argv.first == ARG_BOUNDARY { argv.removeFirst() }

if argv.first == "--version" {
    print("journal-cli \(JOURNAL_CLI_VERSION)")
    exit(0)
}

guard let cmd = argv.first, cmd != "--help", cmd != "-h", cmd != "help" else {
    print(HELP)
    exit(argv.first == nil ? 1 : 0)
}
let rest = Array(argv.dropFirst())

let a = Args(rest, listFlags: listFlags, valueFlags: valueFlags, boolFlags: boolFlags)

switch cmd {
case "list":     cmdList(a)
case "show":     cmdShow(a)
case "search":   cmdSearch(a)
case "export":   cmdExport(a)
case "stats":    cmdStats(a)
case "journals": cmdJournals(a)
case "deleted":  cmdDeleted(a)
case "doctor":   cmdDoctor(a)
case "write":    cmdWrite(a)
case "edit":     cmdEdit(a)
case "delete":   cmdDelete(a)
case "restore":  cmdRestore(a)
case "empty":    cmdEmpty(a)
case "repair-locations": cmdRepairLocations(a)
case "sync-journals": cmdSyncJournals(a)
case "sandbox":  cmdSandbox(a)
case "render":   cmdRender(a)
default:
    die("unknown command '\(cmd)'\n\n\(HELP)")
}
