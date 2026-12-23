import Foundation
import PDFKit

nonisolated enum PDFCompressionLinkVerification {
    private enum Target: Equatable {
        case local(pageIndex: Int?, point: CGPoint, zoom: CGFloat)
        case url(type: String, address: String?)
        case remote(address: String, pageIndex: Int, point: CGPoint)
        case named(PDFActionNamedName)
        case other(type: String?)
    }

    private struct Link: Equatable {
        let bounds: CGRect
        let quadrilateralPoints: [NSValue]?
        let target: Target
    }

    static func preservesLinks(from originalPage: PDFPage, to compressedPage: PDFPage) -> Bool {
        links(on: originalPage) == links(on: compressedPage)
    }

    private static func links(on page: PDFPage) -> [Link] {
        page.annotations.compactMap { annotation in
            guard annotation.type == PDFAnnotationSubtype.link.rawValue else { return nil }
            return Link(
                bounds: annotation.bounds,
                quadrilateralPoints: annotation.quadrilateralPoints,
                target: target(of: annotation, in: page.document)
            )
        }
    }

    private static func target(of annotation: PDFAnnotation, in document: PDFDocument?) -> Target {
        let action = annotation.action
        switch action {
        case let action as PDFActionURL:
            return .url(type: action.type, address: action.url?.absoluteString)
        case let action as PDFActionRemoteGoTo:
            return .remote(address: action.url.absoluteString, pageIndex: action.pageIndex, point: action.point)
        case let action as PDFActionNamed:
            return .named(action.name)
        default:
            break
        }

        if let destination = (action as? PDFActionGoTo)?.destination ?? annotation.destination {
            let pageIndex = destination.page.flatMap { document?.index(for: $0) }
            return .local(pageIndex: pageIndex, point: destination.point, zoom: destination.zoom)
        }
        if let url = annotation.url {
            return .url(type: action?.type ?? "URI", address: url.absoluteString)
        }
        return .other(type: action?.type)
    }
}
