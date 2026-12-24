// WriteCommands.swift — write, edit, delete, restore, empty, sandbox.
import Foundation
import CoreFoundation

// Journal stores entry text as RTF and renders its formatting, so callers
// that already have styled text can hand it over verbatim instead of having
// it flattened through textToRTF.
private func readBodyRTF(_ a: Args) -> (data: Data, plain: String)? {
    // Markdown is rendered into Journal's own rich text; Journal shows no
    // Markdown syntax, so leaving it in place would print it literally.
    if a.has("--markdown"), let md = readBody(a) { return markdownToRTF(md) }
    guard let path = a.value("--body-rtf") else { return nil }
    let full = (path as NSString).expandingTildeInPath
    guard let d = FileManager.default.contents(atPath: full) else {
        die("cannot read --body-rtf file: \(path)")
    }
    guard NSAttributedString(rtf: d, documentAttributes: nil) != nil else {
        die("--body-rtf is not valid RTF: \(path)")
    }
    // rtfToText is what every read path uses, so ZTEXTLENGTH and the
    // emptiness check describe what `show` will actually return.
    return (d, rtfToText(d))
}

private func readBody(_ a: Args) -> String? {
    if let b = a.value("--body") { return b }
    if let f = a.value("--body-file") {
        // A read failure must not look like an empty body: `edit` would take
        // that as "clear the text". An empty file still clears it on purpose.
        let path = (f as NSString).expandingTildeInPath
        guard let d = FileManager.default.contents(atPath: path) else {
            die("cannot read --body-file: \(f)")
        }
        guard let text = String(data: d, encoding: .utf8) else {
            die("--body-file is not valid UTF-8: \(f)")
        }
        return text
    }
    // stdin only when it is a pipe or redirected file; a tty or /dev/null would block
    var st = stat()
    if fstat(0, &st) == 0 {
        let mode = st.st_mode & S_IFMT
        if mode == S_IFIFO || mode == S_IFREG {
            let d = FileHandle.standardInput.readDataToEndOfFile()
            // an empty pipe/file (CI runners, `< /dev/null`-less shells) is no input
            if d.isEmpty { return nil }
            guard let text = String(data: d, encoding: .utf8) else { die("stdin is not valid UTF-8") }
            return text
        }
    }
    return nil
}

private func warnStagingJournal() {
    FileHandle.standardError.write(
        ("warning: this is a Mac-local staging membership. "
         + "Run `sync-journals --journal NAME` for the native Journal.app "
         + "steps required to sync that membership to other devices.\n")
            .data(using: .utf8)!)
}

/// Journal stores a map card's size in the asset row (ZISSLIM), but stores
/// "Off" only in the entry's own CRDT, under `hiddenAssetIDs` — the asset row
/// of a hidden map is byte-identical to a large one (ZISSLIM=0, ZISHIDDEN=0).
/// Verified against a live store: across 5,000+ assets Journal never sets
/// ZISHIDDEN, and on every entry whose CRDT carries `hiddenAssetIDs` the asset
/// rows still read ZISHIDDEN=0. Setting ZISHIDDEN=1 ourselves does not hide the
/// card — it drops the location out of Journal entirely, Places included.
/// We do not author CRDTs, so "off" is not ours to write.
private func locationSlim(_ a: Args, hasLocation: Bool) -> Int {
    guard let presentation = a.value("--location-presentation") else { return 1 }
    guard hasLocation else { die("--location-presentation needs --lat and --lon or --add-location") }
    switch presentation {
    case "small": return 1
    case "large": return 0
    case "off":
        die("--location-presentation off is not supported.\n"
            + "  Journal records a hidden map only in the entry's CRDT, which\n"
            + "  journal-cli does not write. Earlier builds approximated it with\n"
            + "  ZISHIDDEN=1, which makes Journal drop the location altogether —\n"
            + "  no map card AND no Places entry. Use small or large.\n"
            + "  To fix entries written that way: journal-cli repair-locations")
    default: die("--location-presentation must be small or large")
    }
}

// Repeatable explicit location arguments. Split only the first two commas so
// names such as "Seattle, WA" survive unchanged. This is independent of the
// existing replacement flags, whose semantics remain unchanged.
private struct AddedLocation {
    let lat: Double
    let lon: Double
    let name: String

    func visit(at timestamp: Double) -> [String: Any] {
        ["latitude": lat, "longitude": lon, "placeName": name,
         "createdDate": cdNow(), "visitStartTime": timestamp,
         "visitEndTime": timestamp, "horizontalAccuracy": 0,
         "confidenceLevel": 0, "assetSource": "locationPicker"]
    }
}

private func addedLocations(_ a: Args) -> [AddedLocation] {
    let values = a.values("--add-location")
    guard !values.isEmpty else { return [] }
    guard !["--lat", "--lon", "--place", "--city", "--clear-location"].contains(where: a.has) else {
        die("--add-location cannot be combined with location replacement or clearing flags")
    }
    return values.map { raw in
        let parts = raw.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 3, let lat = Double(parts[0]), let lon = Double(parts[1]),
              lat.isFinite, lon.isFinite, (-90...90).contains(lat), (-180...180).contains(lon),
              !parts[2].isEmpty else {
            die("--add-location needs LAT,LON,NAME with valid coordinates and a nonempty name")
        }
        return AddedLocation(lat: lat, lon: lon, name: parts[2])
    }
}

private struct ExistingLocationMap {
    let pk: Int64
    let metadata: [String: Any]
    let visits: [[String: Any]]
}

/// Foundation bridges JSON booleans through NSNumber; they are not coordinates
/// or ordering indices, even when they can be cast to Double or Int.
private func jsonNumber(_ value: Any?) -> NSNumber? {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    return n
}

/// The legacy ordering helper treats unreadable blobs as empty. Validate before
/// it can rewrite existing order, including its final index increment.
private func validateLocationOrdering(_ raw: Any?, adding count: Int) {
    guard let raw = raw else { return } // SQL NULL: no stored ordering
    guard let blob = raw as? Data,
          let pairs = (try? JSONSerialization.jsonObject(with: blob)) as? [Any],
          pairs.count.isMultiple(of: 2) else {
        die("cannot safely append locations: invalid asset ordering")
    }
    var ids: Set<UUID> = []
    var indices: Set<Int> = []
    for i in stride(from: 0, to: pairs.count, by: 2) {
        guard let string = pairs[i] as? String, let id = UUID(uuidString: string),
              ids.insert(id).inserted,
              let number = jsonNumber(pairs[i + 1]), let position = number as? Int,
              position >= 0, position <= Int.max - count - 1,
              indices.insert(position).inserted else {
            die("cannot safely append locations: invalid asset ordering pair")
        }
    }
}

/// Only the reader/writer's known inline version 1, revision 2 representation
/// is eligible. Do not interpret a generic map or overwrite an external-storage
/// reference. Preserve the existing asset's identity and unknown JSON fields.
private func appendableLocationMap(_ db: DB, entryPK: Int64, entryID: Data) -> ExistingLocationMap? {
    let rows = db.query("""
        select Z_PK, ZID, ZPARENTID, ZASSETTYPE, ZASSETMETADATA, ZISHIDDEN, ZISUNDOABLYDELETED,
               ZISFULLYREMOVED, ZISREMOVEDFROMCLOUD, ZISBEINGEDITED
        from ZJOURNALENTRYASSETMO
        where ZENTRY=? and ZASSETTYPE in ('multiPinMap','genericMap')
        """, [entryPK])
    if rows.isEmpty { return nil }
    guard rows.count == 1, let row = rows.first, let pk = row.i("Z_PK"),
          row.s("ZASSETTYPE") == "multiPinMap",
          let assetID = row.b("ZID"), uString(assetID) != nil,
          assetID != entryID, row.b("ZPARENTID") == entryID,
          db.query("select Z_PK from ZJOURNALENTRYASSETMO where ZID=?", [assetID]).count == 1,
          !["ZISHIDDEN", "ZISUNDOABLYDELETED", "ZISFULLYREMOVED", "ZISREMOVEDFROMCLOUD",
            "ZISBEINGEDITED"].contains(where: { row.flag($0) }),
          let blob = row.b("ZASSETMETADATA"), blob.first == 0x01,
          let metadata = parseMeta(blob), jsonNumber(metadata["revision"]).flatMap({ $0 as? Int }) == 2,
          let visits = metadata["visitsData"] as? [[String: Any]], !visits.isEmpty,
          visits.allSatisfy({ visit in
              guard let lat = jsonNumber(visit["latitude"])?.doubleValue,
                    let lon = jsonNumber(visit["longitude"])?.doubleValue else { return false }
              return lat.isFinite && lon.isFinite && (-90...90).contains(lat) && (-180...180).contains(lon)
          }) else {
        die("cannot safely append to this map; use Journal.app to edit its locations")
    }
    return ExistingLocationMap(pk: pk, metadata: metadata, visits: visits)
}

// Render Markdown the way `write --markdown` would, without touching a store.
// Lets callers compare an entry's stored text against what it *should* be,
// which is exact where sniffing for leftover syntax is guesswork.
func cmdRender(_ a: Args) {
    let md = readBody(a) ?? ""
    if a.has("--inline") {
        FileHandle.standardOutput.write(Data(markdownToInlinePlain(md).utf8))
    } else if a.has("--plain") {
        FileHandle.standardOutput.write(Data(markdownToPlain(md).utf8))
    } else {
        FileHandle.standardOutput.write(markdownToRTF(md).data)
    }
}

func cmdWrite(_ a: Args) {
    let rtfBody = readBodyRTF(a)
    let body = rtfBody?.plain ?? (readBody(a) ?? "")
    let media = a.values("--media").map { (($0 as NSString).expandingTildeInPath as NSString).standardizingPath }
    for m in media where !FileManager.default.fileExists(atPath: m) {
        die("media file not found: \(m)")
    }
    media.forEach(checkMediaType)
    if let l = a.value("--link") { checkLinkURL(l) }
    var lp: [String]? = nil
    let lpArgs = a.values("--live-photo")
    if !lpArgs.isEmpty {
        guard lpArgs.count == 2 else { die("--live-photo takes IMAGE then VIDEO (e.g. IMG.heic IMG.mov)") }
        let pair = lpArgs.map { (($0 as NSString).expandingTildeInPath as NSString).standardizingPath }
        guard PHOTO_EXT.contains(ext(pair[0])), VIDEO_EXT.contains(ext(pair[1])) else {
            die("--live-photo takes IMAGE then VIDEO (e.g. IMG.heic IMG.mov)")
        }
        for x in pair where !FileManager.default.fileExists(atPath: x) {
            die("live-photo file not found: \(x)")
        }
        lp = pair
    }
    let lat = a.double("--lat"), lon = a.double("--lon")
    let hasLoc = lat != nil || lon != nil
    if hasLoc && (lat == nil || lon == nil) { die("--lat and --lon must be given together") }
    let locations = addedLocations(a)
    let locationSlim = locationSlim(a, hasLocation: hasLoc || !locations.isEmpty)
    let link = a.value("--link")
    let hasText = !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let title = a.value("--title").map { a.has("--markdown") ? markdownToInlinePlain($0) : $0 }
    let hasTitle = !(title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    if !hasText && !hasTitle && media.isEmpty && lp == nil && !hasLoc && locations.isEmpty && link == nil {
        die("nothing to write (need --title, --body/--body-file/stdin, --media, --live-photo, --link, --lat/--lon, or --add-location)")
    }

    let when = a.value("--date").map(parseDate) ?? Date()
    let ts = cd(when)
    let entryUUID = uid()

    if a.has("--dry-run") {
        var bits: [String] = []
        if hasTitle { bits.append("title") }
        if hasText { bits.append("\(body.count) chars") }
        if !media.isEmpty { bits.append("\(media.count) media") }
        if lp != nil { bits.append("1 live photo") }
        if link != nil { bits.append("1 link") }
        if hasLoc { bits.append(String(format: "location %.5f,%.5f", lat!, lon!)) }
        if !locations.isEmpty { bits.append("\(locations.count) locations") }
        // Resolve the journals as the real write would, so an unknown one fails here too.
        let journals = a.values("--journal") + a.values("--add-journal")
        if !journals.isEmpty {
            _ = withSnapshot { db in journals.map { resolveJournal(db, $0) } }
        }
        for j in journals { bits.append("journal '\(j)'") }
        let f = fixedFormatter("yyyy-MM-dd HH:mm")
        print("DRY RUN: would create entry (\(bits.isEmpty ? "empty" : bits.joined(separator: ", "))) dated \(f.string(from: when)). Nothing written.")
        return
    }
    let created: (pk: Int64, staged: Bool) = withLive(
        allowLiveDefault: a.has("--live"), acceptRisk: a.has("--accept-risk")
    ) { db in
        let (ent, pk) = nextPK(db, "JournalEntryMO")
        db.exec("""
            insert into ZJOURNALENTRYMO
              (Z_PK, Z_ENT, Z_OPT, ZENTRYTYPE, ZID,
               ZENTRYDATE, ZCREATEDDATE, ZUPDATEDDATE, ZMOMENTDATEFORSORTING,
               ZTEXT, ZTITLE, ZTEXTLENGTH, ZSHOWTITLE,
               ZISDRAFT, ZFLAGGED, ZISUPLOADEDTOCLOUD, ZISREMOVEDFROMCLOUD,
               ZISFULLYREMOVED, ZRECENTLYDELETED, ZISTIP,
               ZMINIMUMSUPPORTEDAPPVERSION, ZMINIMUMSUPPORTEDAPPVERSIONMODE)
            values (?,?,1,'blankEntry',?, ?,?,?,?, ?,?,?,?, 0,?,0,0, 0,0,0, 0,0)
            """, [pk, ent, uidBytes(entryUUID), ts, cdNow(), cdNow(), ts,
                  hasText ? (rtfBody?.data ?? textToRTF(body)) : nil,
                  title.map(textToRTF),
                  body.count, title != nil ? 1 : 0,
                  a.has("--bookmark") ? 1 : 0])

        var ordering: [String] = []
        for m in media {
            let atype = VIDEO_EXT.contains(ext(m)) ? "video" : "photo"
            var meta: [String: Any] = ["date": ts]
            if hasLoc {
                meta["latitude"] = lat!; meta["longitude"] = lon!
                if let p = a.value("--place") { meta["placeName"] = p }
            }
            if a.has("--photos-link") {
                if let aid = photosLookup(m) { meta["assetIdentifier"] = aid }
                else {
                    FileHandle.standardError.write(
                        "warning: no Photos-library match for \(URL(fileURLWithPath: m).lastPathComponent)\n"
                            .data(using: .utf8)!)
                }
            }
            let (apk, au) = addAsset(db, entryPK: pk, entryUUID: entryUUID,
                                     type: atype, source: "imagePicker", metadata: meta)
            addFile(db, assetPK: apk, assetUUID: au, entryUUID: entryUUID,
                    srcPath: m, index: 0, resize: !a.has("--no-resize"))
            ordering.append(au)
        }
        if let lp = lp {
            var meta: [String: Any] = ["date": ts]
            if a.has("--photos-link"), let aid = photosLookup(lp[0]) {
                meta["assetIdentifier"] = aid
            }
            let (apk, au) = addAsset(db, entryPK: pk, entryUUID: entryUUID,
                                     type: "livePhoto", source: "imagePicker", metadata: meta)
            addFile(db, assetPK: apk, assetUUID: au, entryUUID: entryUUID,
                    srcPath: lp[0], index: 0, resize: false, plainName: true)
            addFile(db, assetPK: apk, assetUUID: au, entryUUID: entryUUID,
                    srcPath: lp[1], index: 0, resize: false, plainName: true)
            ordering.append(au)
        }
        if let link = link {
            let payload = makeLinkPayload(link, title: a.value("--link-title"))
            let (apk, au) = addAsset(db, entryPK: pk, entryUUID: entryUUID,
                                     type: "link", source: "shareSheet",
                                     metadata: ["data": payload, "date": cdNow()])
            db.exec("update ZJOURNALENTRYASSETMO set ZCONTENTTYPE='unknown' where Z_PK=?", [apk])
            ordering.append(au)
        }
        if hasLoc {
            var visit: [String: Any] = ["latitude": lat!, "longitude": lon!,
                                        "createdDate": cdNow(),
                                        "visitStartTime": ts, "visitEndTime": ts,
                                        "horizontalAccuracy": 0, "confidenceLevel": 0,
                                        "assetSource": "locationPicker"]
            if let p = a.value("--place") { visit["placeName"] = p }
            if let c = a.value("--city") { visit["city"] = c }
            let (_, au) = addAsset(db, entryPK: pk, entryUUID: entryUUID,
                                   type: "multiPinMap", source: "locationPicker",
                                   metadata: ["revision": 2, "visitsData": [visit]],
                                   slim: locationSlim)
            ordering.append(au)
        }
        if !locations.isEmpty {
            let (_, au) = addAsset(db, entryPK: pk, entryUUID: entryUUID,
                                   type: "multiPinMap", source: "locationPicker",
                                   metadata: ["revision": 2, "visitsData": locations.map { $0.visit(at: ts) }],
                                   slim: locationSlim)
            ordering.append(au)
        }
        if !ordering.isEmpty { orderingAppend(db, pk, ordering) }

        // Journal membership is many-to-many in Z_5JOURNALS, and the app shows an entry
        // in every journal it belongs to — so the sidebar doubles as tags. Both flags
        // are repeatable and additive here; nothing is being replaced on a new entry.
        var staged = false
        for jsel in a.values("--journal") + a.values("--add-journal") {
            let j = resolveJournal(db, jsel)
            if !j.isDefault {
                db.exec("insert or ignore into Z_5JOURNALS (Z_5ENTRIES, Z_6JOURNALS) values (?,?)",
                        [pk, j.pk])
                staged = true
            }
        }
        return (pk, staged)
    }

    var bits: [String] = []
    if hasTitle { bits.append("title") }
    if hasText { bits.append("\(body.count) chars") }
    if !media.isEmpty { bits.append("\(media.count) media") }
    if lp != nil { bits.append("1 live photo") }
    if link != nil { bits.append("1 link") }
    if hasLoc { bits.append(String(format: "location %.5f,%.5f", lat!, lon!)) }
    for j in a.values("--journal") + a.values("--add-journal") { bits.append("journal '\(j)'") }
    let f = fixedFormatter("yyyy-MM-dd HH:mm")
    print("Created entry \(created.pk) (\(bits.isEmpty ? "empty" : bits.joined(separator: ", "))) dated \(f.string(from: when)).")
    if a.has("--live") {
        FileHandle.standardError.write(
            "Marked unsynced; Journal.app should upload it on next launch.\n".data(using: .utf8)!)
    }
    if created.staged { warnStagingJournal() }
}

func cmdEdit(_ a: Args) {
    let rtfBody = readBodyRTF(a)
    guard let idStr = a.positional.first, let pk = Int64(idStr) else { die("edit needs an entry id") }
    let body = rtfBody?.plain ?? readBody(a)
    let title = a.value("--title").map { a.has("--markdown") ? markdownToInlinePlain($0) : $0 }
    let media = a.values("--add-media").map { (($0 as NSString).expandingTildeInPath as NSString).standardizingPath }
    for m in media where !FileManager.default.fileExists(atPath: m) {
        die("media file not found: \(m)")
    }
    media.forEach(checkMediaType)
    if let l = a.value("--add-link") { checkLinkURL(l) }
    let lat = a.double("--lat"), lon = a.double("--lon")
    let hasLoc = lat != nil || lon != nil
    if hasLoc && (lat == nil || lon == nil) { die("--lat and --lon must be given together") }
    let locations = addedLocations(a)
    let locationSlim = locationSlim(a, hasLocation: hasLoc || !locations.isEmpty)
    let bookmark: Bool? = a.has("--bookmark") ? true : (a.has("--no-bookmark") ? false : nil)
    let touchesText = body != nil || title != nil
    // Every id must parse: dropping a bad one would apply the rest of the edit
    // and report success for a removal that never happened.
    let removeMedia: [Int64] = a.values("--remove-media").map { v in
        guard let n = Int64(v) else { die("--remove-media takes asset ids (numbers); got '\(v)'") }
        return n
    }
    // Parse the date up front so --dry-run rejects a bad one too.
    let newDate: Double? = a.value("--date").map { cd(parseDate($0)) }
    let addLink = a.value("--add-link")

    if !(touchesText || !media.isEmpty || hasLoc || !locations.isEmpty || a.has("--clear-location")
         || !removeMedia.isEmpty || a.has("--remove-all-media") || addLink != nil
         || a.has("--journal") || a.has("--add-journal") || a.has("--remove-journal")
         || a.value("--date") != nil || bookmark != nil) {
        die("nothing to change")
    }
    // --journal replaces every membership; --add-journal/--remove-journal change one
    // at a time. Together the intent is ambiguous, so refuse rather than guess.
    let moveTo = a.values("--journal")
    let addTo = a.values("--add-journal"), removeFrom = a.values("--remove-journal")
    if !moveTo.isEmpty && !(addTo.isEmpty && removeFrom.isEmpty) {
        die("--journal replaces every membership; use it alone, or use only "
            + "--add-journal/--remove-journal to change memberships one at a time")
    }

    // Every refusal the real edit can make, checked read-only. --dry-run runs
    // it against a snapshot; the real edit runs it inside its transaction
    // before changing anything, so a refusal never leaves a half-applied edit.
    func validate(_ db: DB) -> (row: [String: Any], moves: [JournalRow],
                                adds: [JournalRow], removes: [JournalRow], map: ExistingLocationMap?) {
        guard let row = db.one("""
            select Z_PK, ZID, ZMERGEABLEATTRIBUTES, ZASSETORDERING, ZISFULLYREMOVED, ZISREMOVEDFROMCLOUD, ZRECENTLYDELETED from ZJOURNALENTRYMO where Z_PK=?
            """, [pk]) else { die("no entry with id \(pk)") }
        if touchesText, row.b("ZMERGEABLEATTRIBUTES") != nil, !a.has("--force") {
            die("entry \(pk) carries a ZMERGEABLEATTRIBUTES CRDT (Journal's merge copy\n"
                + "  of the text). Editing ZTEXT alone can be reverted or duplicated on sync.\n"
                + "  Change location/media/date/bookmark freely, edit the text in Journal.app,\n"
                + "  or pass --force to write ZTEXT anyway.")
        }
        if !(moveTo.isEmpty && addTo.isEmpty && removeFrom.isEmpty),
           row.b("ZMERGEABLEATTRIBUTES") != nil {
            die("entry \(pk) already has Journal merge attributes. A direct journal move\n"
                + "  would be Mac-local and can be reverted by iCloud. Move it in Journal.app.")
        }
        if !a.has("--remove-all-media") {
            for apk in removeMedia {
                guard let r = db.one("""
                    select ZASSETTYPE from ZJOURNALENTRYASSETMO where Z_PK=? and ZENTRY=?
                    """, [apk, pk]) else {
                    die("entry \(pk) has no asset \(apk) (see `show \(pk) --json` for ids)")
                }
                let t = r.s("ZASSETTYPE") ?? "?"
                guard MEDIA_TYPES.contains(t) else {
                    die("asset \(apk) is type '\(t)', not media; refusing to remove it")
                }
            }
        }
        // Resolve every journal name before writing, so a typo can't leave a
        // half-applied change.
        let moves = moveTo.map { resolveJournal(db, $0) }
        let adds = addTo.map { resolveJournal(db, $0) }
        let removes = removeFrom.map { resolveJournal(db, $0) }
        if adds.contains(where: { $0.isDefault }) {
            die("the default journal holds every entry that is in no other journal; "
                + "there is no membership to add")
        }
        var map: ExistingLocationMap? = nil
        if !locations.isEmpty {
            guard !["ZISFULLYREMOVED", "ZISREMOVEDFROMCLOUD", "ZRECENTLYDELETED"]
                .contains(where: { row.flag($0) }) else {
                die("cannot append locations to a removed or deleted entry")
            }
            guard let entryID = row.b("ZID"), uString(entryID) != nil else {
                die("cannot append locations: entry has no valid UUID")
            }
            map = appendableLocationMap(db, entryPK: pk, entryID: entryID)
            let additions = media.count + (addLink == nil ? 0 : 1) + (map == nil ? 1 : 0)
            validateLocationOrdering(row["ZASSETORDERING"], adding: additions)
            if map != nil, a.has("--location-presentation") {
                die("--add-location preserves an existing map’s presentation; omit --location-presentation")
            }
        }
        return (row, moves, adds, removes, map)
    }

    if a.has("--dry-run") {
        _ = withSnapshot { db in validate(db) }
        print("DRY RUN: would update entry \(pk). Nothing written.")
        return
    }
    var removed = 0
    var staged = false
    withLive(allowLiveDefault: a.has("--live"), acceptRisk: a.has("--accept-risk")) { db in
        let (row, moves, adds, removes, map) = validate(db)
        let entryUUID = uString(row.b("ZID"))

        var sets: [String] = []
        var vals: [Any?] = []
        if let b = body {
            let blank = b.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            sets += ["ZTEXT=?", "ZTEXTLENGTH=?"]
            vals += [blank ? nil : (rtfBody?.data ?? textToRTF(b)), b.count]
        }
        if let t = title {
            let empty = t.trimmingCharacters(in: .whitespaces).isEmpty
            sets += ["ZTITLE=?", "ZSHOWTITLE=?"]
            vals += [empty ? nil : textToRTF(t), empty ? 0 : 1]
        }
        if let ts = newDate {
            sets += ["ZENTRYDATE=?", "ZMOMENTDATEFORSORTING=?"]; vals += [ts, ts]
        }
        if let bm = bookmark { sets += ["ZFLAGGED=?"]; vals += [bm ? 1 : 0] }
        sets += ["ZUPDATEDDATE=?", "ZENTRYDATAUPDATEDATE=?", "ZISUPLOADEDTOCLOUD=0"]
        vals += [cdNow(), cdNow()]
        vals.append(pk)
        db.exec("update ZJOURNALENTRYMO set \(sets.joined(separator: ", ")) where Z_PK=?", vals)

        if a.has("--clear-location") || hasLoc {
            var gone: Set<String> = []
            for r in db.query("""
                select Z_PK, ZID from ZJOURNALENTRYASSETMO
                where ZENTRY=? and ZASSETTYPE in ('multiPinMap','genericMap')
                """, [pk]) {
                if let au = uString(r.b("ZID")) { gone.insert(au) }
                db.exec("delete from ZJOURNALENTRYASSETFILEATTACHMENTMO where ZASSET=?", [r.i("Z_PK") ?? 0])
                db.exec("delete from ZJOURNALENTRYASSETMO where Z_PK=?", [r.i("Z_PK") ?? 0])
            }
            if !gone.isEmpty { orderingDrop(db, pk, gone) }
        }

        if a.has("--remove-all-media") {
            let pks = db.query("""
                select Z_PK from ZJOURNALENTRYASSETMO
                where ZENTRY=? and ZASSETTYPE in ('photo','video','livePhoto')
                """, [pk]).compactMap { $0.i("Z_PK") }
            removed = removeAssets(db, entryPK: pk, entryUUID: entryUUID, assetPKs: pks)
        } else if !removeMedia.isEmpty {
            removed = removeAssets(db, entryPK: pk, entryUUID: entryUUID, assetPKs: removeMedia)
        }

        var added: [String] = []
        for m in media {
            let atype = VIDEO_EXT.contains(ext(m)) ? "video" : "photo"
            var meta: [String: Any] = ["date": cdNow()]
            if a.has("--photos-link") {
                if let aid = photosLookup(m) { meta["assetIdentifier"] = aid }
                else {
                    FileHandle.standardError.write(
                        "warning: no Photos-library match for \(URL(fileURLWithPath: m).lastPathComponent)\n"
                            .data(using: .utf8)!)
                }
            }
            let (apk, au) = addAsset(db, entryPK: pk, entryUUID: entryUUID ?? uid(),
                                     type: atype, source: "imagePicker", metadata: meta)
            addFile(db, assetPK: apk, assetUUID: au, entryUUID: entryUUID ?? "",
                    srcPath: m, index: 0, resize: !a.has("--no-resize"))
            added.append(au)
        }
        if let link = addLink {
            let payload = makeLinkPayload(link, title: a.value("--link-title"))
            let (apk, au) = addAsset(db, entryPK: pk, entryUUID: entryUUID ?? uid(),
                                     type: "link", source: "shareSheet",
                                     metadata: ["data": payload, "date": cdNow()])
            db.exec("update ZJOURNALENTRYASSETMO set ZCONTENTTYPE='unknown' where Z_PK=?", [apk])
            added.append(au)
        }
        if hasLoc {
            let ets = db.one("select ZENTRYDATE from ZJOURNALENTRYMO where Z_PK=?", [pk])?
                .d("ZENTRYDATE") ?? cdNow()
            var visit: [String: Any] = ["latitude": lat!, "longitude": lon!,
                                        "createdDate": cdNow(),
                                        "visitStartTime": ets, "visitEndTime": ets,
                                        "horizontalAccuracy": 0, "confidenceLevel": 0,
                                        "assetSource": "locationPicker"]
            if let p = a.value("--place") { visit["placeName"] = p }
            if let c = a.value("--city") { visit["city"] = c }
            let (_, au) = addAsset(db, entryPK: pk, entryUUID: entryUUID ?? uid(),
                                   type: "multiPinMap", source: "locationPicker",
                                   metadata: ["revision": 2, "visitsData": [visit]],
                                   slim: locationSlim)
            added.append(au)
        }
        if !locations.isEmpty {
            let ets = db.one("select ZENTRYDATE from ZJOURNALENTRYMO where Z_PK=?", [pk])?
                .d("ZENTRYDATE") ?? cdNow()
            let visits = locations.map { $0.visit(at: ets) }
            if let map = map {
                var metadata = map.metadata
                metadata["visitsData"] = map.visits + visits
                db.exec("""
                    update ZJOURNALENTRYASSETMO
                    set ZASSETMETADATA=?, ZISUPLOADEDTOCLOUD=0 where Z_PK=?
                    """, [metaBlob(metadata), map.pk])
            } else {
                let (_, au) = addAsset(db, entryPK: pk, entryUUID: entryUUID!,
                                       type: "multiPinMap", source: "locationPicker",
                                       metadata: ["revision": 2, "visitsData": visits],
                                       slim: locationSlim)
                added.append(au)
            }
        }
        if !added.isEmpty { orderingAppend(db, pk, added) }

        // --journal keeps its existing meaning: it *moves*, replacing every membership
        // (repeat it to land in several). --add-journal and --remove-journal change one
        // membership without disturbing the others, which makes the sidebar usable as tags.
        // The names were resolved in validate(), before anything changed.
        if !moves.isEmpty {
            db.exec("delete from Z_5JOURNALS where Z_5ENTRIES=?", [pk])
            for j in moves where !j.isDefault {
                db.exec("insert or ignore into Z_5JOURNALS (Z_5ENTRIES, Z_6JOURNALS) values (?,?)",
                        [pk, j.pk])
                staged = true
            }
        }
        for j in adds {
            db.exec("insert or ignore into Z_5JOURNALS (Z_5ENTRIES, Z_6JOURNALS) values (?,?)",
                    [pk, j.pk])
            staged = true
        }
        for j in removes {
            db.exec("delete from Z_5JOURNALS where Z_5ENTRIES=? and Z_6JOURNALS=?", [pk, j.pk])
        }
    }

    var bits: [String] = []
    if body != nil { bits.append("body") }
    if title != nil { bits.append("title") }
    if a.value("--date") != nil { bits.append("date") }
    if let bm = bookmark { bits.append("bookmark=\(bm)") }
    if a.has("--clear-location") && !hasLoc { bits.append("location cleared") }
    if hasLoc { bits.append("location set") }
    if !locations.isEmpty { bits.append("\(locations.count) locations added") }
    if !media.isEmpty { bits.append("\(media.count) media added") }
    if !removeMedia.isEmpty || a.has("--remove-all-media") { bits.append("\(removed) media removed") }
    if addLink != nil { bits.append("1 link added") }
    if !moveTo.isEmpty {
        bits.append("moved to journal " + moveTo.map { "'\($0)'" }.joined(separator: ", "))
    }
    for j in addTo { bits.append("added to '\(j)'") }
    for j in removeFrom { bits.append("removed from '\(j)'") }
    print("Updated entry \(pk) (\(bits.joined(separator: ", "))).")
    if staged { warnStagingJournal() }
}

func cmdDelete(_ a: Args) {
    guard let idStr = a.positional.first, let pk = Int64(idStr) else { die("delete needs an entry id") }
    if a.has("--dry-run") {
        let exists = withSnapshot { db in
            db.one("select Z_PK from ZJOURNALENTRYMO where Z_PK=?", [pk]) != nil }
        if !exists { die("no entry with id \(pk)") }
        print("DRY RUN: would \(a.has("--hard") ? "hard-delete" : "soft-delete") entry \(pk). Nothing written.")
        return
    }
    let what: String = withLive(allowLiveDefault: a.has("--live"), acceptRisk: a.has("--accept-risk")) { db in
        guard let row = db.one("""
            select Z_PK, ZID, ZISUPLOADEDTOCLOUD from ZJOURNALENTRYMO where Z_PK=?
            """, [pk]) else { die("no entry with id \(pk)") }
        if a.has("--hard") && row.flag("ZISUPLOADEDTOCLOUD") && !a.has("--force") {
            die("entry \(pk) has synced to iCloud. A local hard delete does not\n"
                + "  tombstone the CloudKit record, and the entry RESURRECTS on the next\n"
                + "  sync (verified). Use a soft delete (no --hard), delete it in\n"
                + "  Journal.app, or pass --force if you accept the resurrection risk.")
        }
        if a.has("--hard") {
            let apks = db.query("select Z_PK from ZJOURNALENTRYASSETMO where ZENTRY=?", [pk])
                .compactMap { $0.i("Z_PK") }
            for apk in apks {
                db.exec("delete from ZJOURNALENTRYASSETFILEATTACHMENTMO where ZASSET=?", [apk])
            }
            db.exec("delete from ZJOURNALENTRYASSETMO where ZENTRY=?", [pk])
            db.exec("delete from Z_5JOURNALS where Z_5ENTRIES=?", [pk])
            db.exec("delete from ZJOURNALENTRYMO where Z_PK=?", [pk])
            if let eu = uString(row.b("ZID")) { scheduleRemoval(attachDir() + "/" + eu) }
            return "hard-deleted (with \(apks.count) assets)"
        } else {
            db.exec("""
                update ZJOURNALENTRYMO
                set ZRECENTLYDELETED=1, ZRECENTLYDELETEDENTRYDATE=?, ZUPDATEDDATE=?,
                    ZISUPLOADEDTOCLOUD=0
                where Z_PK=?
                """, [cdNow(), cdNow(), pk])
            return "marked deleted (Recently Deleted); deletion will sync"
        }
    }
    print("Entry \(pk) \(what).")
}

func cmdRestore(_ a: Args) {
    guard let idStr = a.positional.first, let pk = Int64(idStr) else { die("restore needs an entry id") }
    if a.has("--dry-run") {
        print("DRY RUN: would restore entry \(pk). Nothing written.")
        return
    }
    withLive(allowLiveDefault: a.has("--live"), acceptRisk: a.has("--accept-risk")) { db in
        guard let row = db.one("""
            select Z_PK, ZRECENTLYDELETED from ZJOURNALENTRYMO where Z_PK=?
            """, [pk]) else { die("no entry with id \(pk)") }
        guard row.flag("ZRECENTLYDELETED") else { die("entry \(pk) is not in Recently Deleted") }
        db.exec("""
            update ZJOURNALENTRYMO
            set ZRECENTLYDELETED=0, ZRECENTLYDELETEDENTRYDATE=NULL,
                ZUPDATEDDATE=?, ZISUPLOADEDTOCLOUD=0
            where Z_PK=?
            """, [cdNow(), pk])
    }
    print("Entry \(pk) restored; the restore will sync.")
}

func cmdEmpty(_ a: Args) {
    if a.has("--dry-run") {
        let n: Int = withSnapshot { db in
            db.query("""
                select Z_PK from ZJOURNALENTRYMO
                where coalesce(ZRECENTLYDELETED,0)=1 and coalesce(ZISFULLYREMOVED,0)=0
                """).count }
        print("DRY RUN: would consider \(n) Recently Deleted entr\(n == 1 ? "y" : "ies"). Nothing written.")
        return
    }
    var purged = 0, skipped = 0
    withLive(allowLiveDefault: a.has("--live"), acceptRisk: a.has("--accept-risk")) { db in
        for r in db.query("""
            select Z_PK, ZID, ZISUPLOADEDTOCLOUD from ZJOURNALENTRYMO
            where coalesce(ZRECENTLYDELETED,0)=1 and coalesce(ZISFULLYREMOVED,0)=0
            """) {
            if r.flag("ZISUPLOADEDTOCLOUD") && !a.has("--force") { skipped += 1; continue }
            let pk = r.i("Z_PK") ?? 0
            for apk in db.query("select Z_PK from ZJOURNALENTRYASSETMO where ZENTRY=?", [pk])
                .compactMap({ $0.i("Z_PK") }) {
                db.exec("delete from ZJOURNALENTRYASSETFILEATTACHMENTMO where ZASSET=?", [apk])
            }
            db.exec("delete from ZJOURNALENTRYASSETMO where ZENTRY=?", [pk])
            db.exec("delete from Z_5JOURNALS where Z_5ENTRIES=?", [pk])
            db.exec("delete from ZJOURNALENTRYMO where Z_PK=?", [pk])
            if let eu = uString(r.b("ZID")) { scheduleRemoval(attachDir() + "/" + eu) }
            purged += 1
        }
    }
    var msg = "Purged \(purged) entr\(purged == 1 ? "y" : "ies")."
    if skipped > 0 {
        msg += " Skipped \(skipped) synced entr\(skipped == 1 ? "y" : "ies"):"
            + " a local purge of synced entries resurrects them from iCloud."
            + " Empty Recently Deleted in Journal.app instead (or --force to purge anyway)."
    }
    print(msg)
}

func cmdSyncJournals(_ a: Args) {
    let selected = a.value("--journal")
    let repairs: [(journal: JournalRow, count: Int64)] = withSnapshot { db in
        let rows: [JournalRow]
        if let selected {
            let journal = resolveJournal(db, selected)
            if journal.isDefault { die("the default journal has no custom membership to audit") }
            rows = [journal]
        } else {
            rows = journalRows(db).filter { !$0.isDefault }
        }
        return rows.compactMap { journal in
            let count = db.one("""
                select count(*) as N
                from Z_5JOURNALS j
                join ZJOURNALENTRYMO e on e.Z_PK=j.Z_5ENTRIES
                where j.Z_6JOURNALS=? and e.ZMERGEABLEATTRIBUTES is null
                  and coalesce(e.ZISFULLYREMOVED,0)=0
                  and coalesce(e.ZRECENTLYDELETED,0)=0
                """, [journal.pk])?.i("N") ?? 0
            return count > 0 ? (journal, count) : nil
        }
    }
    guard !repairs.isEmpty else {
        print("No Mac-local custom-journal memberships found.")
        return
    }
    print("Mac-local memberships that require finalization in Journal.app:")
    for repair in repairs {
        print("  \(repair.journal.name): \(repair.count) entr\(repair.count == 1 ? "y" : "ies")")
    }
    print("""

Direct database relationships do not contain Journal's per-entry iCloud merge data.
For each journal above:
  1. In Journal.app, create a new final journal with a different name.
  2. Open the staging journal, then choose Select Entries > Select All.
  3. Choose Move / Choose Journals and select the new final journal.
  4. Wait until the staging journal shows 0 entries and iCloud finishes syncing.

This command is read-only. --live and --dry-run are accepted for compatibility.
""")
}

// Undo the ZISHIDDEN=1 map assets written by journal-cli 1.2.0's
// `--location-presentation off`. Journal reads such an asset as absent, so the
// entry shows no map AND no place — but the coordinates are still in the row,
// so this repairs in place rather than needing a re-import.
func cmdRepairLocations(_ a: Args) {
    let mode = a.value("--to") ?? "small"
    guard mode == "small" || mode == "large" else { die("--to must be small or large") }
    let slim = mode == "small" ? 1 : 0

    let find = """
        select Z_PK, ZENTRY from ZJOURNALENTRYASSETMO
        where ZASSETTYPE='multiPinMap' and coalesce(ZISHIDDEN,0)=1
        order by ZENTRY
        """
    if a.has("--dry-run") {
        let rows = withSnapshot { db in db.query(find, []) }
        let entries = Set(rows.compactMap { $0.i("ZENTRY") })
        print("DRY RUN: would repair \(rows.count) hidden map asset(s) "
              + "across \(entries.count) entr\(entries.count == 1 ? "y" : "ies") "
              + "to '\(mode)'. Nothing written.")
        return
    }

    let (assets, entries): (Int, Int) = withLive(allowLiveDefault: a.has("--live"),
                                                 acceptRisk: a.has("--accept-risk")) { db in
        let rows = db.query(find, [])
        let entryPKs = Set(rows.compactMap { $0.i("ZENTRY") })
        for r in rows {
            guard let apk = r.i("Z_PK") else { continue }
            // The asset carries its own upload flag and Journal's sync engine
            // honors it, so clearing the entry's alone would leave the fix
            // local -- other devices would keep the hidden map. Not
            // ZUPDATEDDATE: assets only gained that column on newer stores.
            db.exec("""
                update ZJOURNALENTRYASSETMO
                set ZISHIDDEN=0, ZISSLIM=?, ZISUPLOADEDTOCLOUD=0 where Z_PK=?
                """, [slim, apk])
        }
        // Re-upload the entries so the corrected assets reach the other devices.
        for epk in entryPKs {
            db.exec("""
                update ZJOURNALENTRYMO
                set ZUPDATEDDATE=?, ZENTRYDATAUPDATEDATE=?, ZISUPLOADEDTOCLOUD=0
                where Z_PK=?
                """, [cdNow(), cdNow(), epk])
        }
        return (rows.count, entryPKs.count)
    }
    if assets == 0 {
        print("No hidden map assets found. Nothing to repair.")
        return
    }
    print("Repaired \(assets) map asset(s) across \(entries) "
          + "entr\(entries == 1 ? "y" : "ies") to '\(mode)'.")
}

func cmdSandbox(_ a: Args) {
    guard let dir = a.value("--dir") else { die("sandbox needs --dir") }
    let src = a.value("--from").map { ($0 as NSString).expandingTildeInPath } ?? DEFAULT_DB
    guard FileManager.default.fileExists(atPath: src) else { die("source store not found: \(src)") }
    do { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
    catch { die("cannot create \(dir): \(error.localizedDescription)") }
    let base = "moments.sqlite"
    let dst = dir + "/" + base
    func real(_ p: String) -> String { URL(fileURLWithPath: p).resolvingSymlinksInPath().standardizedFileURL.path }
    if real(src) == real(dst) { die("sandbox --from and --dir name the same store: \(src)") }
    // Copy beside the destination and swap it in only once the copy is good,
    // so a failed copy never costs the store that was already there.
    let tmp = dst + ".journal-cli-" + uid()
    if let err = sqliteBackup(from: src, to: tmp) {
        try? FileManager.default.removeItem(atPath: tmp)
        if !FileManager.default.isReadableFile(atPath: src) {
            die("permission denied reading \(src)\n"
                + "  Grant Full Disk Access, or seed from a backup with --from.")
        }
        die("could not copy \(src): \(err)")
    }
    for suf in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: dst + suf) }
    guard rename(tmp, dst) == 0 else {
        try? FileManager.default.removeItem(atPath: tmp)
        die("could not move the copy into \(dst): \(String(cString: strerror(errno)))")
    }
    try? FileManager.default.createDirectory(atPath: dir + "/Attachments",
                                             withIntermediateDirectories: true)
    print(dir + "/" + base)
}
