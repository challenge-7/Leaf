//
//  Room.swift
//  Leaf
//
//  Created by Gabriel Groppo on 28/12/26.
//

import CloudKit

struct Room: Identifiable{
    let id: CKRecord.ID
    var name: String
    var isDefault: Bool
}
