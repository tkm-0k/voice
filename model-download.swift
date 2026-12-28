import Foundation
import CryptoKit

enum ModelDownload {
    static let source = URL(string:"https://huggingface.co/handy-computer/cohere-transcribe-2.0-gguf/resolve/c5ee570b152bafdede71a08da15a10526d889209/cohere-transcribe-2.0-Q8_0.gguf")!
    static let digest = "5541edf296d1c2eac72aa299d653ad750dc1161c8986e1a3df560c3f1507d9ca"
    static let bytes: Int64 = 2_352_361_856

    static func verify(_ file: URL, expected: String = digest) throws {
        let input = try FileHandle(forReadingFrom:file)
        defer { try? input.close() }
        var hash = SHA256()
        while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
            hash.update(data:data)
        }
        guard hash.finalize().map({String(format:"%02x",$0)}).joined() == expected else {
            throw RecognitionError("The model failed verification. Try the download again.")
        }
    }

    static func fetch(_ completion: @escaping (Result<URL, Error>) -> Void) -> URLSessionDownloadTask {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let session = URLSession(configuration:config)
        let task = session.downloadTask(with:source) { file, response, error in
            let result = Result { () throws -> URL in
                if let error { throw error }
                guard let file, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw RecognitionError("Could not download the model. Check your connection or choose a local file.")
                }
                try verify(file)
                let target = try createModelFolder().appendingPathComponent(defaultModelFilename)
                try FileManager.default.moveItem(at:file,to:target)
                return target
            }
            DispatchQueue.main.async { completion(result) }
        }
        task.resume()
        session.finishTasksAndInvalidate()
        return task
    }
}
