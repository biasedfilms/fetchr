import Foundation
import Testing
import FetchrCore

@Test(arguments: ["file:///tmp/a", "--exec", "http://", "https://u:p@host.test", "https://a.test/\nx", "ftp://a.test"])
func rejectsUnexpectedInput(_ input: String) {
    #expect(throws: MediaRequest.Failure.invalidAddress) { try MediaRequest(input) }
}

@Test func preservesQueryAsOneArgument() throws {
    let url = "https://example.test/v?q=a&b=%20"
    let request = try MediaRequest(url)
    let directory = URL(fileURLWithPath: "/tmp/local test")
    for args in [request.inspectionArguments, try request.originalArguments(in: directory)] {
        #expect(Array(args.suffix(2)) == ["--", url])
        #expect(args.contains("--ignore-config"))
        #expect(!args.contains("--enable-file-urls"))
    }
}

@Test func decodesRecords() {
    #expect(EngineEvent(line: #"F_PATH "/tmp/Manado 01.mp4""#) == .candidate(path: "/tmp/Manado 01.mp4"))
    #expect(EngineEvent(line: #"F_PROGRESS "downloading" 16384"#) == .transfer(status: "downloading", bytes: 16384))
    #expect(EngineEvent(line: #"F_PROGRESS "finished" NA"#) == .transfer(status: "finished", bytes: nil))
}

@Test(arguments: ["[download] 50%", "F_PATH 7", #"F_PATH "../../a""#, #"F_PROGRESS "x" -1"#])
func ignoresInvalidRecords(_ line: String) {
    #expect(EngineEvent(line: line) == nil)
}

@Test func boundsRecordSize() {
    let oversized = "F_PATH " + String(repeating: "x", count: 65_537)
    let event = EngineEvent(line: oversized)
    #expect(event == nil)
}
