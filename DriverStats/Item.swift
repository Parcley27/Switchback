//
//  Item.swift
//  DriverStats
//
//  Created by Pierce Oxley on 7/6/26.
//

import Foundation
import SwiftData

@Model
final class Item {
    var timestamp: Date = Date()

    init(timestamp: Date) {
        self.timestamp = timestamp
    }
}
