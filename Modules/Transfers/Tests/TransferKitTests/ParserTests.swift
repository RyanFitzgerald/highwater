import Testing

@testable import TransferKit

private let header = ",bytes_in,bytes_out,\n"

private func parse(_ text: String) throws -> [NettopParser.Boundary] {
  var parser = NettopParser()
  return try text.utf8.compactMap { try parser.accept($0) }
}

@Test func installedSchemaAndQuotedCSV() throws {
  let text =
    header + "com.example.fake worker.234,300,12,\n"
    + "time,,bytes_out,extra,bytes_in\r\n"
    + "\"12:00:00\",\"fake, \"\"worker\"\".one.235\",\"45\",unused,\"3\"\r\n"
    + "process,bytes_in,bytes_out\n"
    + "partial.2,4"
  let events = try parse(text)
  #expect(events.count == 3)
  #expect(events[0].previous == nil)
  #expect(events[1].previous == [234: TransferBytes(sentBytes: 12, receivedBytes: 300)])
  #expect(events[2].previous == [235: TransferBytes(sentBytes: 45, receivedBytes: 3)])
}

private let invalidInputs: [String] = [
  "x.1,1,2,\n",
  ",bytes_out,bytes_out,\n",
  ",bytes_in,bytes_out,bytes_in,\n",
  "time,bytes_in,bytes_out,\n",
  header + "x.-4,1,2,\n",
  header + "x,1,2,\n",
  header + "x.12a,1,2,\n",
  header + "x.12,-1,2,\n",
  header + "x.12,1.0,2,\n",
  header + "x.12,1024 KiB,2,\n",
  header + "x.12,1,+2,\n",
  header + "x.12,1,,\n",
  header + "x.12,1,9223372036854775808,\n",
  header + "x.12,1,2,\ny.12,3,4,\n",
  header + "x.12,1,2\n",
  header + "\"x.12,1,2,\n",
  header + "\"x.12\"junk,1,2,\n",
  "time,,bytes_in,bytes_out\n1,x.1,0,0\n2,x.2,0,0\n",
  "time,,bytes_in,bytes_out\n1,x.1,0,0\ntime,,bytes_in,bytes_out\n1,x.1,0,0\n",
]

@Test(arguments: invalidInputs)
func rejectAmbiguity(_ input: String) {
  #expect(throws: TransferFailure.self) { try parse(input + header) }
}

@Test func bufferLimits() {
  #expect(throws: TransferFailure.limit) {
    try parse(String(repeating: "x", count: NettopParser.lineLimit + 1))
  }
  let rows = (1...NettopParser.rowLimit + 1).map { "x.\($0),1,1,\n" }.joined()
  #expect(throws: TransferFailure.limit) { try parse(header + rows) }
}

@Test func onlyExternalNumericProcessDeltas() {
  #expect(
    NettopHelper.arguments == [
      "-n", "-x", "-P", "-d", "-L", "0", "-s", "15",
      "-t", "external", "-J", "bytes_in,bytes_out",
    ])
}

@Test func invalidCounterCannotSupplyAnyBytesOrHideADuplicate() throws {
  let rows = "x.10,1,-1,\n" + "y.11,7,5,\n" + "z.12,18446744073709551615,10,\n"
  let events = try parse(header + rows + header)
  #expect(events.last?.previous == [11: TransferBytes(sentBytes: 5, receivedBytes: 7)])
  #expect(events.last?.rejectedRows == 2)
  #expect(throws: TransferFailure.duplicate) { try parse(header + rows + "x.10,0,1,\n") }
}
