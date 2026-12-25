import CalibreLibrary
import Foundation
import KindleFormat

extension EbookMetadata {
    /// The library's record of a book, in the shape the Kindle writers take. calibre stores a
    /// comma inside an author's name as "|" ("Lindsay C. Gibson| PhD").
    public init(book: Book) {
        self.init(title: book.title)
        authors = book.authors.map { $0.replacingOccurrences(of: "|", with: ",") }
        if authors == ["Unknown"] { authors = [] }
        publisher = book.publisher
        published = book.pubdate
        comments = book.comments
        isbn = book.isbn
        tags = book.tags
        asin = book.uuid
    }
}
