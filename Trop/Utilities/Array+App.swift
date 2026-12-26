//
//  Array+App.swift
//  Trop
//
//  Created by 686udjie on 26/12/2026.
//

import Foundation

extension Array where Element == String {
    /// The strings as a C argument list, as mpv commands take them
    func withUnsafeCArg<T>(_ body: (UnsafeMutablePointer<UnsafePointer<CChar>?>?) -> T) -> T {
        let cstrings = map { strdup($0) }
        defer { cstrings.forEach { free($0) } }
        var ptrs = cstrings.map { UnsafePointer($0) } + [nil]
        return ptrs.withUnsafeMutableBufferPointer { buf in
            body(buf.baseAddress)
        }
    }
}
