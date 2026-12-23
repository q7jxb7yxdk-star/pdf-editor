import Foundation

nonisolated enum PDFFormFieldTreeError: LocalizedError {
    case invalidStructure
    case encryptedDocumentUnsupported

    var errorDescription: String? {
        switch self {
        case .invalidStructure:
            "The PDF form field tree could not be registered safely. The original document has not been changed."
        case .encryptedDocumentUnsupported:
            "Creating form fields in this encrypted PDF is not supported. Save an unprotected copy first. The original document has not been changed."
        }
    }
}

/// PDFKit serializes new Widgets without registering them in /AcroForm/Fields.
/// Append only field dictionaries and the catalog; never rewrite page content.
/// This accepts PDFKit's classic-xref output, and fails closed on encryption or
/// unsupported structures. Foreign field roots and AcroForm resources survive.
nonisolated struct PDFFormFieldTreeWriter {
    func write(_ data: Data, fields: [PDFFormDesignField]) throws -> Data {
        let source = [UInt8](data)
        let xref = try FormCrossReference(source: source)
        guard xref.encryptionReference == nil else {
            throw PDFFormFieldTreeError.encryptedDocumentUnsupported
        }
        let resolver = FormObjectResolver(source: source, entries: xref.entries)
        let catalog = try resolver.object(xref.root).body
        let pages = try FormPageTreeReader(resolver: resolver).pageReferences(catalog: catalog)
        var objects: [FormPDFReference: [UInt8]] = [:]
        if let metadata = FormPDFDictionaryEditor.reference(named: "Metadata", in: catalog),
           let stream = try resolver.streamObject(metadata),
           FormPDFDictionaryEditor.name(named: "Type", in: stream.dictionary) == "Metadata",
           FormPDFDictionaryEditor.name(named: "Subtype", in: stream.dictionary) == "XML",
           FormPDFDictionaryEditor.rawValue(named: "Filter", in: stream.dictionary) == nil,
           Self.hasFlateHeader(stream.data) {
            // PDFKit can compress an existing XMP packet while omitting the
            // corresponding filter entry. Strict consumers then try to parse
            // the compressed bytes as UTF-8. Append a corrected version of the
            // same stream object without touching its payload or page content.
            let dictionary = try Self.set("Filter", "/FlateDecode", in: stream.dictionary)
            objects[metadata] = Self.stream(dictionary: dictionary, data: stream.data)
        }
        var next = xref.size
        func allocate() -> FormPDFReference {
            defer { next += 1 }
            return FormPDFReference(objectNumber: next, generation: 0)
        }
        func body(_ ref: FormPDFReference) throws -> [UInt8] {
            if let changed = objects[ref] { return changed }
            return try resolver.object(ref).body
        }
        func resolvedValue(_ key: String, _ dictionary: [UInt8]) throws -> [UInt8]? {
            if let ref = FormPDFDictionaryEditor.reference(named: key, in: dictionary) {
                return try body(ref)
            }
            return FormPDFDictionaryEditor.rawValue(named: key, in: dictionary)
        }
        func refs(_ key: String, _ dictionary: [UInt8]) throws -> [FormPDFReference] {
            guard let value = try resolvedValue(key, dictionary) else { return [] }
            return try FormPDFDictionaryEditor.references(in: value)
        }
        let oldForm = try resolvedValue("AcroForm", catalog) ?? Array("<< >>".utf8)
        var roots: [FormPDFReference] = []
        var visited = Set<FormPDFReference>()
        // Remove stale authored roots left behind when PDFKit removes Widgets.
        // Mixed foreign trees are retained, pruning only our identified nodes.
        func prune(_ ref: FormPDFReference, depth: Int) throws -> Bool {
            guard depth < 64, visited.count < 100_000, visited.insert(ref).inserted else {
                throw PDFFormFieldTreeError.invalidStructure
            }
            var dictionary = try body(ref)
            let preservesSignedField =
                FormPDFDictionaryEditor.name(named: "FT", in: dictionary) == "Sig" &&
                FormPDFDictionaryEditor.value(named: "PDFEditorSigned", in: dictionary) == "true" &&
                FormPDFDictionaryEditor.rawValue(named: "V", in: dictionary) != nil
            if preservesSignedField {
                return true
            }
            if Self.identifier(in: dictionary) != nil ||
                FormPDFDictionaryEditor.value(named: "PDFEditorFormGroup", in: dictionary) == "true" {
                return false
            }
            let children = try refs("Kids", dictionary)
            if !children.isEmpty {
                let kept = try children.filter { try prune($0, depth: depth + 1) }
                if kept.count != children.count {
                    if kept.isEmpty { return false }
                    dictionary = try Self.set("Kids", Self.array(kept), in: dictionary)
                    objects[ref] = dictionary
                }
            }
            return true
        }
        for root in try refs("Fields", oldForm) where !visited.contains(root) {
            if try prune(root, depth: 0) { roots.append(root) }
        }

        guard Set(fields.map(\.id)).count == fields.count else { throw PDFFormFieldTreeError.invalidStructure }
        let expected = Dictionary(uniqueKeysWithValues: fields.map { ($0.id, $0) })
        var widgets: [UUID: FormPDFReference] = [:]
        for (pageIndex, pageRef) in pages.enumerated() {
            for ref in try refs("Annots", body(pageRef)) {
                let dictionary = try body(ref)
                guard FormPDFDictionaryEditor.name(named: "Subtype", in: dictionary) == "Widget" else { continue }
                if let id = Self.identifier(in: dictionary) {
                    let preservesSignedField =
                        FormPDFDictionaryEditor.name(named: "FT", in: dictionary) == "Sig" &&
                        FormPDFDictionaryEditor.value(named: "PDFEditorSigned", in: dictionary) == "true" &&
                        FormPDFDictionaryEditor.rawValue(named: "V", in: dictionary) != nil
                    if expected[id] == nil, preservesSignedField {
                        continue
                    }
                    guard expected[id]?.pageIndex == pageIndex,
                          widgets.updateValue(ref, forKey: id) == nil else {
                        throw PDFFormFieldTreeError.invalidStructure
                    }
                } else if !visited.contains(ref) {
                    // A pre-existing standalone Widget may also lack /Fields.
                    // Follow its existing Parent chain; do not flatten foreign groups.
                    var root = ref
                    var ancestors = Set<FormPDFReference>()
                    while let parent = FormPDFDictionaryEditor.reference(named: "Parent", in: try body(root)) {
                        guard ancestors.count < 64, ancestors.insert(root).inserted else {
                            throw PDFFormFieldTreeError.invalidStructure
                        }
                        root = parent
                    }
                    if !roots.contains(root) { roots.append(root) }
                }
            }
        }
        guard Set(widgets.keys) == Set(expected.keys) else { throw PDFFormFieldTreeError.invalidStructure }

        // Empty text appearances have no font resources in PDFKit output.
        // Supply a portable default for subsequent filling in other readers.
        var form = oldForm
        if fields.contains(where: { $0.kind == .text || $0.kind.isChoice }) {
            var resources = try resolvedValue("DR", form) ?? Array("<< >>".utf8)
            var fonts = try resolvedValue("Font", resources) ?? Array("<< >>".utf8)
            let font = allocate()
            objects[font] = Array("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8)
            var fontName = "PDFEditorFormFont"
            while FormPDFDictionaryEditor.rawValue(named: fontName, in: fonts) != nil { fontName += "X" }
            fonts = try Self.set(fontName, font.pdfSyntax, in: fonts)
            // Preserve raw bytes, including non-UTF8 strings in foreign resources.
            resources = try Self.setBytes("Font", fonts, in: resources)
            form = try Self.setBytes("DR", resources, in: form)
            for field in fields where field.kind == .text || field.kind.isChoice {
                let ref = widgets[field.id]!
                let appearance = "(/\(fontName) \(field.fontSize) Tf 0 g)"
                objects[ref] = try Self.set("DA", appearance, in: body(ref))
            }
        }
        for field in fields where field.kind != .radioButton {
            let ref = widgets[field.id]!
            var widget = try Self.set("Parent", nil, in: body(ref))
            if field.kind == .checkBox {
                widget = try Self.set("DV", "/" + (field.isDefaultSelected ? field.exportValue : "Off"), in: widget)
                widget = try Self.set("PDFEditorDefaultChoice", nil, in: widget)
            } else if field.kind == .text {
                widget = try Self.set("FT", "/Tx", in: widget)
                widget = try Self.set("Ff", field.isMultiline ? "4096" : "0", in: widget)
                widget = try Self.set("V", field.value.isEmpty ? nil : Self.pdfString(field.value), in: widget)
                // PDFKit treats an absent /DV as the current /V after reopen.
                // Preserve an intentionally empty default with an empty string.
                widget = try Self.set("DV", Self.pdfString(field.defaultValue), in: widget)
            } else if field.kind.isChoice {
                let options = "[" + field.choices.map {
                    "[\(Self.pdfString($0)) \(Self.pdfString($0))]"
                }.joined(separator: " ") + "]"
                widget = try Self.set("FT", "/Ch", in: widget)
                widget = try Self.set("Ff", field.kind == .dropdown ? "131072" : "0", in: widget)
                widget = try Self.set("Opt", options, in: widget)
                widget = try Self.set("V", field.value.isEmpty ? nil : Self.pdfString(field.value), in: widget)
                // PDFKit treats an absent /DV as the current /V after reopen.
                // Preserve an intentionally empty default with an empty string.
                widget = try Self.set("DV", Self.pdfString(field.defaultValue), in: widget)
                widget = try Self.set("I", nil, in: widget)
            } else if field.kind.isDigitalSignature {
                widget = try Self.set("FT", "/Sig", in: widget)
                widget = try Self.set("Ff", "0", in: widget)
                // A field is not digitally signed until /V contains a
                // signature dictionary. Never turn the visual placeholder into
                // a purported signature or carry PDFKit placeholder values.
                widget = try Self.set("V", nil, in: widget)
                widget = try Self.set("DV", nil, in: widget)
            }
            objects[ref] = widget
            roots.append(ref)
        }
        for name in Set(fields.filter { $0.kind == .radioButton }.map(\.name)).sorted() {
            let group = fields.filter { $0.kind == .radioButton && $0.name == name }
            let parent = allocate()
            let kids = group.map { widgets[$0.id]! }
            let selected = group.first(where: \.isSelected)?.exportValue ?? "Off"
            let defaultChoice = group.first(where: \.isDefaultSelected)?.exportValue ?? "Off"
            objects[parent] = Array(("<< /FT /Btn /T \(Self.pdfString(name)) /Ff 32768 " +
                "/Kids \(Self.array(kids)) /V /\(selected) /DV /\(defaultChoice) /PDFEditorFormGroup true >>").utf8)
            for ref in kids {
                var widget = try body(ref)
                for key in ["T", "FT", "Ff", "V", "DV", "PDFEditorDefaultChoice"] { widget = try Self.set(key, nil, in: widget) }
                objects[ref] = try Self.set("Parent", parent.pdfSyntax, in: widget)
            }
            roots.append(parent)
        }
        form = try Self.set("Fields", Self.array(roots), in: form)
        let formRef = allocate()
        objects[formRef] = form
        objects[xref.root] = try Self.set("AcroForm", formRef.pdfSyntax, in: catalog)

        var output = data
        output.append(10)
        var offsets: [(FormPDFReference, Int)] = []
        for ref in objects.keys.sorted(by: { $0.objectNumber < $1.objectNumber }) {
            offsets.append((ref, output.count))
            output.append(contentsOf: "\(ref.objectNumber) \(ref.generation) obj\n".utf8)
            output.append(contentsOf: objects[ref]!)
            output.append(contentsOf: "\nendobj\n".utf8)
        }
        let start = output.count
        output.append(contentsOf: "xref\n".utf8)
        for (ref, offset) in offsets {
            guard offset < 10_000_000_000 else { throw PDFFormFieldTreeError.invalidStructure }
            output.append(contentsOf: "\(ref.objectNumber) 1\n".utf8)
            output.append(contentsOf: String(format: "%010lld %05d n \n", Int64(offset), ref.generation).utf8)
        }
        output.append(contentsOf: "trailer\n<< /Size \(next) /Root \(xref.root.pdfSyntax) /Prev \(xref.startXRef)".utf8)
        if let info = xref.infoValue {
            output.append(contentsOf: " /Info ".utf8)
            output.append(contentsOf: info)
        }
        if let id = xref.identifierValue {
            output.append(contentsOf: " /ID ".utf8)
            output.append(contentsOf: id)
        }
        output.append(contentsOf: " >>\nstartxref\n\(start)\n%%EOF\n".utf8)
        return output
    }

    private static func identifier(in dictionary: [UInt8]) -> UUID? {
        guard let raw = FormPDFDictionaryEditor.rawValue(named: "PDFEditorFormID", in: dictionary) else { return nil }
        // PDFKit writes our UUID marker as ASCII; accept UTF-16 hex as well.
        if raw.first == 40, raw.last == 41 {
            return UUID(uuidString: String(decoding: raw.dropFirst().dropLast(), as: UTF8.self))
        }
        if raw.first == 60, raw.last == 62 {
            let hex = raw.dropFirst().dropLast().filter { !$0.isFormPDFWhitespace }
            guard hex.count % 2 == 0 else { return nil }
            var bytes = Data()
            let digits = Array(hex)
            for index in stride(from: 0, to: digits.count, by: 2) {
                guard let byte = UInt8(String(decoding: digits[index...index + 1], as: UTF8.self), radix: 16) else { return nil }
                bytes.append(byte)
            }
            return String(data: bytes, encoding: bytes.starts(with: [254, 255]) ? .utf16 : .utf8).flatMap(UUID.init(uuidString:))
        }
        return nil
    }

    private static func array(_ refs: [FormPDFReference]) -> String { "[" + refs.map(\.pdfSyntax).joined(separator: " ") + "]" }
    private static func hasFlateHeader(_ data: [UInt8]) -> Bool {
        guard data.count >= 2 else { return false }
        let compressionMethod = data[0] & 0x0F
        let compressionInfo = data[0] >> 4
        let header = (Int(data[0]) << 8) | Int(data[1])
        let usesPresetDictionary = data[1] & 0x20 != 0
        return compressionMethod == 8 && compressionInfo <= 7 &&
            header.isMultiple(of: 31) && !usesPresetDictionary
    }
    private static func stream(dictionary: [UInt8], data: [UInt8]) -> [UInt8] {
        dictionary + Array("\nstream\n".utf8) + data + Array("\nendstream".utf8)
    }
    private static func pdfString(_ value: String) -> String {
        "<FEFF" + value.utf16.map { String(format: "%04X", $0) }.joined() + ">"
    }
    fileprivate static func set(_ key: String, _ value: String?, in dictionary: [UInt8]) throws -> [UInt8] {
        try setBytes(key, value.map { Array($0.utf8) }, in: dictionary)
    }
    private static func setBytes(_ key: String, _ value: [UInt8]?, in dictionary: [UInt8]) throws -> [UInt8] {
        guard dictionary.starts(with: [60, 60]), dictionary.suffix(2) == [62, 62] else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        var result = dictionary
        while let range = FormPDFDictionaryEditor.entryRange(named: key, in: result) { result.removeSubrange(range) }
        if let value { result.insert(contentsOf: Array(" /\(key) ".utf8) + value + [32], at: result.count - 2) }
        return result
    }
}

nonisolated struct PDFImageCompressionSource {
    enum Encoding {
        case jpeg
        case flate
    }

    let data: Data
    let width: Int
    let height: Int
    let components: Int
    let encoding: Encoding
    let isMasked: Bool
    let iccProfile: PDFImageICCProfile?
    let canReencodeAsJPEG: Bool
}

nonisolated enum PDFImageCompressionCandidate {
    case jpeg(data: Data, width: Int, height: Int)
    case deflatedJPEG(Data)
    case flate(data: Data, usesPNGPredictor: Bool)
}

nonisolated struct PDFImageICCProfile {
    let data: Data
    let isFlateEncoded: Bool
}

/// Rewrite qualifying image streams in a classic PDF without regenerating
/// page content, annotations, actions, or other document objects.
nonisolated struct PDFImageStreamRewriter {
    private enum ImageColorSpace {
        case deviceRGB
        case deviceGray
        case icc(FormPDFReference)
    }

    private struct ImageStream {
        let dictionary: [UInt8]
        let dictionaryStart: Int
        let payload: Range<Int>
        let width: Int
        let height: Int
        let components: Int
        let encoding: PDFImageCompressionSource.Encoding
        let colorSpace: ImageColorSpace
        let softMask: FormPDFReference?
    }

    func rewrite(
        _ data: Data,
        onImageProgress: (_ completed: Int, _ total: Int) -> Void,
        candidatesForImage: (_ image: PDFImageCompressionSource) throws -> [PDFImageCompressionCandidate]
    ) throws -> Data? {
        try Task.checkCancellation()
        let data = data.startIndex == 0 ? data : Data(data)
        let source = [UInt8](data)
        guard let xref = try? FormCrossReference(source: source),
              xref.encryptionReference == nil,
              FormPDFDictionaryEditor.hasUniqueUnescapedKeys(in: xref.trailer),
              FormPDFDictionaryEditor.rawValue(named: "Prev", in: xref.trailer) == nil,
              xref.entries.count == xref.size,
              xref.entries[0]?.offset == -1 else {
            return nil
        }
        let active = xref.entries.filter { $0.value.offset >= 0 }
            .sorted { $0.value.offset < $1.value.offset }
        guard let first = active.first,
              let last = active.last, last.value.offset < xref.startXRef,
              let root = xref.entries[xref.root.objectNumber],
              root.offset >= 0, root.generation == xref.root.generation else {
            return nil
        }
        let resolver = FormObjectResolver(source: source, entries: xref.entries)
        let firstReference = FormPDFReference(objectNumber: first.key, generation: first.value.generation)
        guard let firstObject = try? resolver.object(firstReference),
              FormPDFDictionaryEditor.rawValue(named: "Linearized", in: firstObject.body) == nil else {
            return nil
        }

        var masks = Set<FormPDFReference>()
        var compatibleSoftMasks: [FormPDFReference: (width: Int, height: Int)] = [:]
        var streams: [FormPDFReference: ImageStream] = [:]
        for index in active.indices {
            try Task.checkCancellation()
            let entry = active[index]
            let next = index + 1 < active.count ? active[index + 1].value.offset : xref.startXRef
            guard entry.value.offset < next else { return nil }
            let reference = FormPDFReference(objectNumber: entry.key, generation: entry.value.generation)
            guard var scanner = try? resolver.bodyScanner(reference) else { return nil }
            let dictionaryStart = scanner.index
            let startsWithDictionary = scanner.readToken() == "<<"
            scanner.index = dictionaryStart
            if !startsWithDictionary {
                guard scanner.consumeValue() != nil,
                      scanner.readToken() == "endobj", scanner.index <= next else { return nil }
                continue
            }
            guard let dictionary = scanner.readCompoundValue(), scanner.index <= next else { return nil }
            let afterDictionary = scanner.index
            let followingToken = scanner.readToken()
            if followingToken == "endobj", scanner.index <= next { continue }
            scanner.index = afterDictionary
            guard followingToken == "stream",
                  let payload = try? resolver.streamPayload(
                    dictionary: dictionary, scanner: &scanner, resolvesIndirectLength: true
                  ),
                  scanner.readToken() == "endobj", scanner.index <= next else { return nil }
            guard FormPDFDictionaryEditor.name(named: "Subtype", in: dictionary) == "Image" else { continue }
            guard FormPDFDictionaryEditor.hasUniqueUnescapedKeys(in: dictionary) else { return nil }
            for key in ["Mask", "SMask"] {
                if let mask = FormPDFDictionaryEditor.reference(named: key, in: dictionary) {
                    masks.insert(mask)
                }
            }
            guard directInteger("BitsPerComponent", in: dictionary) == 8,
                  let width = directInteger("Width", in: dictionary), width > 0,
                  let height = directInteger("Height", in: dictionary), height > 0,
                  ["Mask", "ImageMask", "SMaskInData", "Decode", "DecodeParms", "Alternates", "F",
                   "FFilter", "FDecodeParms", "Matte"]
                    .allSatisfy({ FormPDFDictionaryEditor.rawValue(named: $0, in: dictionary) == nil }),
                  let colorSpace = imageColorSpace(dictionary),
                  let components = colorComponentCount(colorSpace, resolver: resolver) else {
                continue
            }
            let softMask = FormPDFDictionaryEditor.reference(named: "SMask", in: dictionary)
            guard softMask != nil || FormPDFDictionaryEditor.rawValue(named: "SMask", in: dictionary) == nil else {
                continue
            }
            let encoding: PDFImageCompressionSource.Encoding
            switch FormPDFDictionaryEditor.name(named: "Filter", in: dictionary) {
            case "DCTDecode":
                encoding = .jpeg
            case "FlateDecode":
                if case .deviceGray = colorSpace, softMask == nil {
                    compatibleSoftMasks[reference] = (width, height)
                }
                encoding = .flate
            default:
                continue
            }
            streams[reference] = ImageStream(
                dictionary: dictionary, dictionaryStart: dictionaryStart, payload: payload,
                width: width, height: height, components: components, encoding: encoding,
                colorSpace: colorSpace, softMask: softMask
            )
        }

        var output = Data()
        var offsets: [Int: Int] = [:]
        var unchangedStart = 0
        var savedBytes = 0
        let totalImages = streams.keys.lazy.filter { !masks.contains($0) }.count
        var completedImages = 0
        if totalImages > 0 {
            onImageProgress(completedImages, totalImages)
        }
        let streamMarker = Array("\nstream\n".utf8)
        for entry in active {
            try Task.checkCancellation()
            offsets[entry.key] = entry.value.offset - savedBytes
            let reference = FormPDFReference(objectNumber: entry.key, generation: entry.value.generation)
            guard !masks.contains(reference), let image = streams[reference] else { continue }
            try autoreleasepool {
                guard let source = compressionSource(
                    for: image, in: data, resolver: resolver, compatibleSoftMasks: compatibleSoftMasks
                ) else { return }
                let oldLength = image.payload.upperBound - image.dictionaryStart
                var shortestLength = oldLength
                var best: (dictionary: [UInt8], data: Data)?
                for candidate in try candidatesForImage(source) {
                    guard let replacement = try replacement(for: candidate, of: image, source: source) else { continue }
                    let newLength = replacement.dictionary.count + streamMarker.count + replacement.data.count
                    if newLength < shortestLength {
                        best = replacement
                        shortestLength = newLength
                    }
                }
                guard let best else { return }

                output.append(data[unchangedStart..<image.dictionaryStart])
                output.append(contentsOf: best.dictionary)
                output.append(contentsOf: streamMarker)
                output.append(best.data)
                unchangedStart = image.payload.upperBound
                savedBytes += oldLength - shortestLength
            }
            completedImages += 1
            onImageProgress(completedImages, totalImages)
        }
        guard savedBytes > 0 else { return nil }
        output.append(data[unchangedStart..<xref.startXRef])
        try appendCrossReference(xref, offsets: offsets, to: &output)
        return output.count < data.count ? output : nil
    }

    private func compressionSource(
        for image: ImageStream, in data: Data, resolver: FormObjectResolver,
        compatibleSoftMasks: [FormPDFReference: (width: Int, height: Int)]
    ) -> PDFImageCompressionSource? {
        let payload = data[image.payload]
        if image.encoding == .jpeg, !payload.starts(with: [0xFF, 0xD8]) { return nil }

        let hasCompatibleMask: Bool
        if let mask = image.softMask {
            let size = compatibleSoftMasks[mask]
            hasCompatibleMask = size?.width == image.width && size?.height == image.height
        } else {
            hasCompatibleMask = true
        }

        let profile: PDFImageICCProfile?
        let hasSupportedColorSpace: Bool
        if image.encoding == .flate, case let .icc(reference) = image.colorSpace {
            profile = iccProfile(reference, components: image.components, resolver: resolver, data: data)
            hasSupportedColorSpace = profile != nil
        } else {
            profile = nil
            hasSupportedColorSpace = true
        }
        let canReencodeAsJPEG = hasCompatibleMask && hasSupportedColorSpace && (
            image.encoding == .jpeg || FormPDFDictionaryEditor.rawValue(named: "ColorTransform", in: image.dictionary) == nil
        )
        return PDFImageCompressionSource(
            data: payload, width: image.width, height: image.height, components: image.components,
            encoding: image.encoding, isMasked: image.softMask != nil, iccProfile: profile,
            canReencodeAsJPEG: canReencodeAsJPEG
        )
    }

    private func replacement(
        for candidate: PDFImageCompressionCandidate, of image: ImageStream, source: PDFImageCompressionSource
    ) throws -> (dictionary: [UInt8], data: Data)? {
        var dictionary = image.dictionary
        let replacementData: Data
        switch candidate {
        case let .jpeg(data, width, height):
            guard source.canReencodeAsJPEG,
                  width > 0, width <= image.width, height > 0, height <= image.height,
                  !source.isMasked || (width == image.width && height == image.height),
                  data.starts(with: [0xFF, 0xD8]) else { return nil }
            if source.encoding == .flate {
                dictionary = try PDFFormFieldTreeWriter.set("Filter", "/DCTDecode", in: dictionary)
            }
            if width != image.width {
                dictionary = try PDFFormFieldTreeWriter.set("Width", String(width), in: dictionary)
            }
            if height != image.height {
                dictionary = try PDFFormFieldTreeWriter.set("Height", String(height), in: dictionary)
            }
            dictionary = try PDFFormFieldTreeWriter.set("ColorTransform", nil, in: dictionary)
            replacementData = data
        case let .deflatedJPEG(data):
            guard source.encoding == .jpeg else { return nil }
            dictionary = try PDFFormFieldTreeWriter.set("Filter", "[/FlateDecode /DCTDecode]", in: dictionary)
            replacementData = data
        case let .flate(data, usesPNGPredictor):
            guard source.encoding == .flate else { return nil }
            if usesPNGPredictor {
                let parameters = "<< /Predictor 15 /Colors \(image.components) /BitsPerComponent 8 /Columns \(image.width) >>"
                dictionary = try PDFFormFieldTreeWriter.set("DecodeParms", parameters, in: dictionary)
            }
            replacementData = data
        }
        guard !replacementData.isEmpty else { return nil }
        dictionary = try PDFFormFieldTreeWriter.set("Length", String(replacementData.count), in: dictionary)
        return (dictionary, replacementData)
    }

    private func directInteger(_ key: String, in dictionary: [UInt8]) -> Int? {
        guard let value = FormPDFDictionaryEditor.rawValue(named: key, in: dictionary) else { return nil }
        var scanner = FormPDFByteScanner(bytes: value)
        guard let number = scanner.readToken().flatMap(Int.init), scanner.readToken() == nil else { return nil }
        return number
    }

    private func imageColorSpace(_ dictionary: [UInt8]) -> ImageColorSpace? {
        guard let color = FormPDFDictionaryEditor.rawValue(named: "ColorSpace", in: dictionary) else { return nil }
        var scanner = FormPDFByteScanner(bytes: color)
        let name = scanner.readToken()
        if name == "/DeviceRGB" { return scanner.readToken() == nil ? .deviceRGB : nil }
        if name == "/DeviceGray" { return scanner.readToken() == nil ? .deviceGray : nil }
        guard name == "[", scanner.readToken() == "/ICCBased",
              let number = scanner.readToken().flatMap(Int.init),
              let generation = scanner.readToken().flatMap(Int.init), scanner.readToken() == "R",
              scanner.readToken() == "]", scanner.readToken() == nil else {
            return nil
        }
        return .icc(FormPDFReference(objectNumber: number, generation: generation))
    }

    private func colorComponentCount(_ colorSpace: ImageColorSpace, resolver: FormObjectResolver) -> Int? {
        switch colorSpace {
        case .deviceRGB:
            return 3
        case .deviceGray:
            return 1
        case let .icc(reference):
            guard let profile = try? resolver.object(reference),
                  let components = directInteger("N", in: profile.body), components == 1 || components == 3,
                  FormPDFDictionaryEditor.rawValue(named: "Range", in: profile.body) == nil else { return nil }
            return components
        }
    }

    private func iccProfile(
        _ reference: FormPDFReference, components: Int, resolver: FormObjectResolver, data: Data
    ) -> PDFImageICCProfile? {
        guard var scanner = try? resolver.bodyScanner(reference),
              let dictionary = scanner.readCompoundValue(),
              FormPDFDictionaryEditor.hasUniqueUnescapedKeys(in: dictionary),
              directInteger("N", in: dictionary) == components,
              ["Range", "DecodeParms", "F", "FFilter", "FDecodeParms"]
                .allSatisfy({ FormPDFDictionaryEditor.rawValue(named: $0, in: dictionary) == nil }),
              let payload = try? resolver.streamPayload(
                dictionary: dictionary, scanner: &scanner, resolvesIndirectLength: true
              ) else { return nil }
        let flateEncoded = FormPDFDictionaryEditor.name(named: "Filter", in: dictionary) == "FlateDecode"
        guard flateEncoded || FormPDFDictionaryEditor.rawValue(named: "Filter", in: dictionary) == nil else {
            return nil
        }
        return PDFImageICCProfile(data: data[payload], isFlateEncoded: flateEncoded)
    }

    private func appendCrossReference(
        _ xref: FormCrossReference, offsets: [Int: Int], to output: inout Data
    ) throws {
        let start = output.count
        output.append(contentsOf: "xref\n0 \(xref.size)\n".utf8)
        let freeNumbers = xref.entries.keys.filter { offsets[$0] == nil }.sorted()
        var freeIndex = 0
        for number in 0..<xref.size {
            guard let entry = xref.entries[number] else { throw PDFFormFieldTreeError.invalidStructure }
            let value: Int
            let state: String
            if let offset = offsets[number] {
                value = offset
                state = "n"
            } else {
                freeIndex += 1
                value = freeIndex < freeNumbers.count ? freeNumbers[freeIndex] : 0
                state = "f"
            }
            guard value < 10_000_000_000 else { throw PDFFormFieldTreeError.invalidStructure }
            let generation = number == 0 ? 65535 : entry.generation
            output.append(contentsOf: String(format: "%010lld %05d %@ \n", Int64(value), generation, state).utf8)
        }
        output.append(contentsOf: "trailer\n".utf8)
        output.append(contentsOf: xref.trailer)
        output.append(contentsOf: "\nstartxref\n\(start)\n%%EOF\n".utf8)
    }
}

nonisolated private struct FormPDFReference: Hashable {
    let objectNumber: Int
    let generation: Int

    var pdfSyntax: String { "\(objectNumber) \(generation) R" }
}

nonisolated private struct FormPDFIndirectObject {
    let reference: FormPDFReference
    let body: [UInt8]
}

nonisolated private struct FormPDFStreamObject {
    let dictionary: [UInt8]
    let data: [UInt8]
}

nonisolated private struct FormCrossReference {
    let entries: [Int: (offset: Int, generation: Int)]
    let root: FormPDFReference
    let size: Int
    let startXRef: Int
    let trailer: [UInt8]
    let infoValue: [UInt8]?
    let identifierValue: [UInt8]?
    let encryptionReference: FormPDFReference?

    init(source: [UInt8]) throws {
        guard let startXRef = Self.lastStartXRef(in: source),
              source.indices.contains(startXRef) else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        self.startXRef = startXRef
        var entries: [Int: (offset: Int, generation: Int)] = [:]
        var visitedOffsets = Set<Int>()
        var offset: Int? = startXRef
        var latestTrailer: [UInt8]?
        while let currentOffset = offset {
            guard visitedOffsets.insert(currentOffset).inserted else {
                throw PDFFormFieldTreeError.invalidStructure
            }
            let section = try Self.parseSection(source: source, offset: currentOffset)
            guard FormPDFDictionaryEditor.rawValue(named: "XRefStm", in: section.trailer) == nil else {
                throw PDFFormFieldTreeError.invalidStructure
            }
            if FormPDFDictionaryEditor.rawValue(named: "Encrypt", in: section.trailer) != nil {
                throw PDFFormFieldTreeError.encryptedDocumentUnsupported
            }
            if latestTrailer == nil { latestTrailer = section.trailer }
            for (objectNumber, entry) in section.entries where entries[objectNumber] == nil {
                entries[objectNumber] = entry
            }
            offset = FormPDFDictionaryEditor.integer(named: "Prev", in: section.trailer)
        }
        self.entries = entries

        guard let trailer = latestTrailer,
              let root = FormPDFDictionaryEditor.reference(named: "Root", in: trailer),
              let size = FormPDFDictionaryEditor.integer(named: "Size", in: trailer) else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        self.root = root
        guard size > 0, size < Int.max - source.count,
              size > (entries.keys.max() ?? 0),
              FormPDFDictionaryEditor.rawValue(named: "XRefStm", in: trailer) == nil else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        self.size = size
        self.trailer = trailer
        infoValue = FormPDFDictionaryEditor.rawValue(named: "Info", in: trailer)
        identifierValue = FormPDFDictionaryEditor.rawValue(named: "ID", in: trailer)
        encryptionReference = FormPDFDictionaryEditor.reference(named: "Encrypt", in: trailer)
    }

    private static func parseSection(
        source: [UInt8],
        offset: Int
    ) throws -> (
        entries: [Int: (offset: Int, generation: Int)],
        trailer: [UInt8]
    ) {
        guard source.indices.contains(offset) else { throw PDFFormFieldTreeError.invalidStructure }
        var scanner = FormPDFByteScanner(bytes: source, index: offset)
        guard scanner.readToken() == "xref" else {
            // PDFKit's full serialization produces a classic xref table.
            // Do not guess offsets for compressed/hybrid cross-reference data.
            throw PDFFormFieldTreeError.invalidStructure
        }
        var entries: [Int: (offset: Int, generation: Int)] = [:]
        while true {
            guard let token = scanner.readToken() else {
                throw PDFFormFieldTreeError.invalidStructure
            }
            if token == "trailer" { break }
            guard let firstObject = Int(token),
                  let countToken = scanner.readToken(),
                  let count = Int(countToken), firstObject >= 0, count >= 0,
                  count <= source.count / 6, firstObject <= Int.max - count else {
                throw PDFFormFieldTreeError.invalidStructure
            }
            for objectNumber in firstObject..<(firstObject + count) {
                guard let offsetToken = scanner.readToken(),
                      let generationToken = scanner.readToken(),
                      let state = scanner.readToken(),
                      let entryOffset = Int(offsetToken),
                      let generation = Int(generationToken), (0...65535).contains(generation),
                      entryOffset >= 0, state == "n" || state == "f" else {
                    throw PDFFormFieldTreeError.invalidStructure
                }
                // Keep free-entry tombstones so older revisions cannot revive them.
                entries[objectNumber] = (state == "n" ? entryOffset : -1, generation)
            }
        }
        guard let trailer = scanner.readCompoundValue() else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        return (entries, trailer)
    }

    private static func lastStartXRef(in source: [UInt8]) -> Int? {
        let marker = Array("startxref".utf8)
        guard let markerIndex = source.lastFormRange(of: marker)?.lowerBound else { return nil }
        var scanner = FormPDFByteScanner(bytes: source, index: markerIndex + marker.count)
        return scanner.readToken().flatMap(Int.init)
    }
}

nonisolated private struct FormObjectResolver {
    let source: [UInt8]
    let entries: [Int: (offset: Int, generation: Int)]

    func object(_ reference: FormPDFReference) throws -> FormPDFIndirectObject {
        var scanner = try bodyScanner(reference)
        guard let body = scanner.readCompoundValue() else { throw PDFFormFieldTreeError.invalidStructure }
        return FormPDFIndirectObject(reference: reference, body: body)
    }

    func bodyScanner(_ reference: FormPDFReference) throws -> FormPDFByteScanner {
        guard let entry = entries[reference.objectNumber],
              entry.generation == reference.generation,
              source.indices.contains(entry.offset) else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        var scanner = FormPDFByteScanner(bytes: source, index: entry.offset)
        guard scanner.readToken() == String(reference.objectNumber),
              scanner.readToken() == String(reference.generation),
              scanner.readToken() == "obj" else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        scanner.skipWhitespaceAndComments()
        return scanner
    }

    func streamObject(_ reference: FormPDFReference) throws -> FormPDFStreamObject? {
        var scanner = try bodyScanner(reference)
        guard let dictionary = scanner.readCompoundValue() else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        guard let payload = try streamPayload(dictionary: dictionary, scanner: &scanner) else { return nil }
        return FormPDFStreamObject(dictionary: dictionary, data: Array(source[payload]))
    }

    func streamPayload(
        dictionary: [UInt8], scanner: inout FormPDFByteScanner, resolvesIndirectLength: Bool = false
    ) throws -> Range<Int>? {
        scanner.skipWhitespaceAndComments()
        guard scanner.readToken() == "stream" else { return nil }
        var start = scanner.index
        guard start < source.count else { throw PDFFormFieldTreeError.invalidStructure }
        if source[start] == 0x0D {
            start += 1
            if start < source.count, source[start] == 0x0A { start += 1 }
        } else if source[start] == 0x0A {
            start += 1
        } else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        let rawLength: [UInt8]?
        if resolvesIndirectLength, let reference = FormPDFDictionaryEditor.reference(named: "Length", in: dictionary) {
            rawLength = try object(reference).body
        } else {
            rawLength = FormPDFDictionaryEditor.rawValue(named: "Length", in: dictionary)
        }
        guard let rawLength else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        var lengthScanner = FormPDFByteScanner(bytes: rawLength)
        guard let length = lengthScanner.readToken().flatMap(Int.init),
              lengthScanner.readToken() == nil,
              length >= 0, start <= source.count - length else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        let end = start + length
        scanner.index = end
        guard scanner.readToken() == "endstream" else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        return start..<end
    }
}

nonisolated private struct FormPageTreeReader {
    let resolver: FormObjectResolver

    func pageReferences(catalog: [UInt8]) throws -> [FormPDFReference] {
        guard let pages = FormPDFDictionaryEditor.reference(named: "Pages", in: catalog) else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        var visited = Set<FormPDFReference>()
        return try collectPages(pages, visited: &visited, depth: 0)
    }

    private func collectPages(
        _ reference: FormPDFReference,
        visited: inout Set<FormPDFReference>, depth: Int
    ) throws -> [FormPDFReference] {
        guard depth < 64, visited.count < 100_000, visited.insert(reference).inserted else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        let object = try resolver.object(reference)
        if FormPDFDictionaryEditor.name(named: "Type", in: object.body) == "Page" {
            return [reference]
        }
        guard FormPDFDictionaryEditor.name(named: "Type", in: object.body) == "Pages",
              let kidsValue = FormPDFDictionaryEditor.rawValue(named: "Kids", in: object.body) else {
            throw PDFFormFieldTreeError.invalidStructure
        }
        let array: [UInt8]
        if let ref = FormPDFDictionaryEditor.reference(named: "Kids", in: object.body) {
            array = try resolver.object(ref).body
        } else { array = kidsValue }
        let kids = try FormPDFDictionaryEditor.references(in: array)
        return try kids.flatMap { try collectPages($0, visited: &visited, depth: depth + 1) }
    }
}

nonisolated private enum FormPDFDictionaryEditor {
    static func hasUniqueUnescapedKeys(in dictionary: [UInt8]) -> Bool {
        var scanner = FormPDFByteScanner(bytes: dictionary)
        guard scanner.readToken() == "<<" else { return false }
        var keys = Set<String>()
        while let key = scanner.readToken() {
            if key == ">>" { return scanner.readToken() == nil }
            guard key.first == "/", !key.contains("#"), keys.insert(key).inserted,
                  scanner.consumeValue() != nil else { return false }
        }
        return false
    }

    static func reference(named name: String, in dictionary: [UInt8]) -> FormPDFReference? {
        guard let raw = rawValue(named: name, in: dictionary) else { return nil }
        var scanner = FormPDFByteScanner(bytes: raw)
        guard let object = scanner.readToken().flatMap(Int.init),
              let generation = scanner.readToken().flatMap(Int.init),
              scanner.readToken() == "R" else { return nil }
        return FormPDFReference(objectNumber: object, generation: generation)
    }

    static func integer(named name: String, in dictionary: [UInt8]) -> Int? {
        rawValue(named: name, in: dictionary).flatMap {
            var scanner = FormPDFByteScanner(bytes: $0)
            return scanner.readToken().flatMap(Int.init)
        }
    }

    static func name(named name: String, in dictionary: [UInt8]) -> String? {
        guard let raw = rawValue(named: name, in: dictionary) else { return nil }
        var scanner = FormPDFByteScanner(bytes: raw)
        guard let token = scanner.readToken(), token.first == "/" else { return nil }
        return String(token.dropFirst())
    }

    static func value(named name: String, in dictionary: [UInt8]) -> String? {
        rawValue(named: name, in: dictionary).map {
            String(bytes: $0, encoding: .isoLatin1) ?? ""
        }
    }

    static func rawValue(named name: String, in dictionary: [UInt8]) -> [UInt8]? {
        guard let range = entryRange(named: name, in: dictionary) else { return nil }
        var scanner = FormPDFByteScanner(bytes: dictionary, index: range.lowerBound)
        guard scanner.readToken() == "/\(name)" else { return nil }
        scanner.skipWhitespaceAndComments()
        let valueStart = scanner.index
        guard let valueEnd = scanner.consumeValue() else { return nil }
        return Array(dictionary[valueStart..<valueEnd])
    }

    static func references(in value: [UInt8]) throws -> [FormPDFReference] {
        var scanner = FormPDFByteScanner(bytes: value)
        guard scanner.readToken() == "[" else { throw PDFFormFieldTreeError.invalidStructure }
        var result: [FormPDFReference] = []
        while let first = scanner.readToken() {
            if first == "]" {
                guard scanner.readToken() == nil else { throw PDFFormFieldTreeError.invalidStructure }
                return result
            }
            guard let object = Int(first), object > 0,
                  let generation = scanner.readToken().flatMap(Int.init), (0...65535).contains(generation),
                  scanner.readToken() == "R" else { throw PDFFormFieldTreeError.invalidStructure }
            result.append(FormPDFReference(objectNumber: object, generation: generation))
        }
        throw PDFFormFieldTreeError.invalidStructure
    }

    static func entryRange(named name: String, in dictionary: [UInt8]) -> Range<Int>? {
        var scanner = FormPDFByteScanner(bytes: dictionary)
        guard scanner.readToken() == "<<" else { return nil }
        while true {
            scanner.skipWhitespaceAndComments()
            let keyStart = scanner.index
            guard let key = scanner.readToken(), key != ">>" else { return nil }
            scanner.skipWhitespaceAndComments()
            guard let valueEnd = scanner.consumeValue() else { return nil }
            if key == "/\(name)" {
                return keyStart..<valueEnd
            }
        }
    }
}

nonisolated private struct FormPDFByteScanner {
    let bytes: [UInt8]
    var index: Int = 0
    private var nestingDepth = 0

    init(bytes: [UInt8], index: Int = 0) { self.bytes = bytes; self.index = index }

    mutating func skipWhitespaceAndComments() {
        while index < bytes.count {
            if bytes[index].isFormPDFWhitespace {
                index += 1
            } else if bytes[index] == 0x25 {
                while index < bytes.count, bytes[index] != 0x0A, bytes[index] != 0x0D {
                    index += 1
                }
            } else {
                break
            }
        }
    }

    mutating func readToken() -> String? {
        skipWhitespaceAndComments()
        guard index < bytes.count else { return nil }
        let start = index
        if bytes[index] == 0x3C, index + 1 < bytes.count, bytes[index + 1] == 0x3C {
            index += 2
        } else if bytes[index] == 0x3E, index + 1 < bytes.count, bytes[index + 1] == 0x3E {
            index += 2
        } else if bytes[index] == 0x2F {
            index += 1
            while index < bytes.count,
                  !bytes[index].isFormPDFWhitespace,
                  !bytes[index].isFormPDFDelimiter {
                index += 1
            }
        } else if bytes[index].isFormPDFDelimiter {
            index += 1
        } else {
            while index < bytes.count,
                  !bytes[index].isFormPDFWhitespace,
                  !bytes[index].isFormPDFDelimiter {
                index += 1
            }
        }
        return String(bytes: bytes[start..<index], encoding: .isoLatin1)
    }

    mutating func readCompoundValue() -> [UInt8]? {
        skipWhitespaceAndComments()
        let start = index
        guard let end = consumeValue() else { return nil }
        return Array(bytes[start..<end])
    }

    mutating func consumeValue() -> Int? {
        skipWhitespaceAndComments()
        guard index < bytes.count else { return nil }
        if bytes[index] == 0x28 { return consumeLiteralString() }
        if bytes[index] == 0x3C {
            if index + 1 < bytes.count, bytes[index + 1] == 0x3C {
                return consumeContainer(open: [0x3C, 0x3C], close: [0x3E, 0x3E])
            }
            return consumeHexString()
        }
        if bytes[index] == 0x5B {
            return consumeContainer(open: [0x5B], close: [0x5D])
        }

        guard let first = readToken() else { return nil }
        if Int(first) != nil {
            let saved = index
            if let second = readToken(), Int(second) != nil, readToken() == "R" {
                return index
            }
            index = saved
        }
        return index
    }

    private mutating func consumeLiteralString() -> Int? {
        var depth = 0
        var escaped = false
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if escaped {
                escaped = false
            } else if byte == 0x5C {
                escaped = true
            } else if byte == 0x28 {
                depth += 1
            } else if byte == 0x29 {
                depth -= 1
                if depth == 0 { return index }
            }
        }
        return nil
    }

    private mutating func consumeHexString() -> Int? {
        index += 1
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte == 0x3E { return index }
        }
        return nil
    }

    private mutating func consumeContainer(open: [UInt8], close: [UInt8]) -> Int? {
        guard nestingDepth < 64 else { return nil }
        nestingDepth += 1
        defer { nestingDepth -= 1 }
        index += open.count
        while index < bytes.count {
            skipWhitespaceAndComments()
            if bytes[index...].starts(with: close) {
                index += close.count
                return index
            }
            guard consumeValue() != nil else { return nil }
        }
        return nil
    }
}

private extension UInt8 {
    nonisolated var isFormPDFWhitespace: Bool {
        self == 0 || self == 9 || self == 10 || self == 12 || self == 13 || self == 32
    }

    nonisolated var isFormPDFDelimiter: Bool {
        switch self {
        case 0x28, 0x29, 0x3C, 0x3E, 0x5B, 0x5D, 0x7B, 0x7D, 0x2F, 0x25:
            true
        default:
            false
        }
    }
}

private extension Array where Element == UInt8 {
    nonisolated func lastFormRange(of needle: [UInt8]) -> Range<Int>? {
        guard !needle.isEmpty, needle.count <= count else { return nil }
        var index = count - needle.count
        while true {
            if self[index..<(index + needle.count)].elementsEqual(needle) {
                return index..<(index + needle.count)
            }
            if index == 0 { return nil }
            index -= 1
        }
    }
}
