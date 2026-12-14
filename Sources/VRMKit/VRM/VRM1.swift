#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

public struct VRM1: Sendable {
    /// The `VRMC_vrm` spec versions this type models.
    public static func supports(specVersion: String) -> Bool {
        specVersion == "1.0" || specVersion == "1.0-beta"
    }

    /// The underlying glTF document.
    public let document: GLTFDocument
    public let specVersion: String
    public let meta: Meta
    public let humanoid: Humanoid
    public let firstPerson: FirstPerson?
    public let lookAt: LookAt?
    public let expressions: Expressions?
    public let springBone: SpringBone?
    public let extensions: JSONValue?
    public let extras: JSONValue?

    /// Initialize from VRM 1.0 data, resolving external resources against `rootDirectory`.
    public init(data: Data, rootDirectory: URL? = nil) throws {
        try self.init(document: GLTFDocument(data: data, rootDirectory: rootDirectory))
    }

    /// Initialize from an already-loaded document, so deciding a file's version does
    /// not mean parsing it twice.
    public init(document: GLTFDocument) throws {
        self.document = document

        let extensions = try document.gltf.rootExtensions()
        let vrm = try extensions["VRMC_vrm"] ??? .keyNotFound("VRMC_vrm")
        specVersion = try vrm.string("specVersion")
            ??? .dataInconsistent("VRMC_vrm.specVersion is missing or not a string")
        guard VRM1.supports(specVersion: specVersion) else {
            throw VRMError._notSupported("VRMC_vrm specVersion \(specVersion)")
        }

        meta = try JSONValue.object(vrm["meta"]?.dictionaryValue ?? [:]).decode(Meta.self)
        humanoid = try vrm.decodeJSON(Humanoid.self, forKey: "humanoid")
        firstPerson = try vrm.decodeJSONIfPresent(FirstPerson.self, forKey: "firstPerson")
        lookAt = try vrm.decodeJSONIfPresent(LookAt.self, forKey: "lookAt")
        expressions = try vrm.decodeJSONIfPresent(Expressions.self, forKey: "expressions")
        // An unsupported spring bone version costs the physics, not the model: the rig
        // checks the version and leaves such a spring out.
        springBone = try extensions["VRMC_springBone"]?.decode(SpringBone.self)
        self.extensions = try vrm.decodeJSONIfPresent(JSONValue.self, forKey: "extensions")
        extras = try vrm.decodeJSONIfPresent(JSONValue.self, forKey: "extras")
    }
}

public extension VRM1 {
    /// What the model's author states about it. A tool writing a value the spec does not
    /// define, or leaving out one it requires, does not stop the model loading, as with
    /// UniVRM, so such a value reads as one the model does not state.
    struct Meta: Decodable, Sendable {
        public let name: String?
        public let version: String?
        public let authors: [String]
        public let copyrightInformation: String?
        public let contactInformation: String?
        public let references: [String]?
        public let thirdPartyLicenses: String?
        public let thumbnailImage: Int?
        public let licenseUrl: String?
        public let avatarPermission: AvatarPermissionType?
        public let allowExcessivelyViolentUsage: Bool?
        public let allowExcessivelySexualUsage: Bool?
        public let commercialUsage: CommercialUsageType?
        public let allowPoliticalOrReligiousUsage: Bool?
        public let allowAntisocialOrHateUsage: Bool?
        public let creditNotation: CreditNotationType?
        public let allowRedistribution: Bool?
        public let modification: ModificationType?
        public let otherLicenseUrl: String?
        public let extensions: JSONValue?
        public let extras: JSONValue?

        private enum CodingKeys: String, CodingKey {
            case name, version, authors, copyrightInformation, contactInformation, references
            case thirdPartyLicenses, thumbnailImage, licenseUrl, avatarPermission
            case allowExcessivelyViolentUsage, allowExcessivelySexualUsage, commercialUsage
            case allowPoliticalOrReligiousUsage, allowAntisocialOrHateUsage, creditNotation
            case allowRedistribution, modification, otherLicenseUrl, extensions, extras
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = container.valueIfReadable(String.self, forKey: .name)
            version = container.valueIfReadable(String.self, forKey: .version)
            authors = container.valueIfReadable([String].self, forKey: .authors) ?? []
            copyrightInformation = container.valueIfReadable(String.self, forKey: .copyrightInformation)
            contactInformation = container.valueIfReadable(String.self, forKey: .contactInformation)
            references = container.valueIfReadable([String].self, forKey: .references)
            thirdPartyLicenses = container.valueIfReadable(String.self, forKey: .thirdPartyLicenses)
            thumbnailImage = container.valueIfReadable(Int.self, forKey: .thumbnailImage)
            licenseUrl = container.valueIfReadable(String.self, forKey: .licenseUrl)
            avatarPermission = container.valueIfReadable(AvatarPermissionType.self, forKey: .avatarPermission)
            allowExcessivelyViolentUsage = container.valueIfReadable(Bool.self, forKey: .allowExcessivelyViolentUsage)
            allowExcessivelySexualUsage = container.valueIfReadable(Bool.self, forKey: .allowExcessivelySexualUsage)
            commercialUsage = container.valueIfReadable(CommercialUsageType.self, forKey: .commercialUsage)
            allowPoliticalOrReligiousUsage = container.valueIfReadable(Bool.self, forKey: .allowPoliticalOrReligiousUsage)
            allowAntisocialOrHateUsage = container.valueIfReadable(Bool.self, forKey: .allowAntisocialOrHateUsage)
            creditNotation = container.valueIfReadable(CreditNotationType.self, forKey: .creditNotation)
            allowRedistribution = container.valueIfReadable(Bool.self, forKey: .allowRedistribution)
            modification = container.valueIfReadable(ModificationType.self, forKey: .modification)
            otherLicenseUrl = container.valueIfReadable(String.self, forKey: .otherLicenseUrl)
            extensions = try container.decodeIfPresent(JSONValue.self, forKey: .extensions)
            extras = try container.decodeIfPresent(JSONValue.self, forKey: .extras)
        }

        public enum AvatarPermissionType: String, Decodable, Sendable {
            case onlyAuthor
            case onlySeparatelyLicensedPerson
            case everyone
        }

        public enum CommercialUsageType: String, Decodable, Sendable {
            case personalNonProfit
            case personalProfit
            case corporation
        }

        public enum CreditNotationType: String, Decodable, Sendable {
            case required
            case unnecessary
        }

        public enum ModificationType: String, Decodable, Sendable {
            case prohibited
            case allowModification
            case allowModificationRedistribution
        }
    }

    struct Humanoid: Decodable, Sendable {
        public let humanBones: HumanBones
        public let extensions: JSONValue?
        public let extras: JSONValue?

        /// The nodes the rig maps its bones to, decoded from VRM 1.0's per-bone properties
        /// into one dictionary so both versions read the same. Unknown bones are ignored.
        public struct HumanBones: Decodable, Sendable {
            public let bones: [HumanoidBone: HumanBone]

            /// The node the rig maps `bone` to, or nil when it does not rig it.
            public subscript(bone: HumanoidBone) -> HumanBone? { bones[bone] }

            /// The bones VRM 1.0 requires of every humanoid.
            static let required: [HumanoidBone] = [
                .hips, .spine, .head,
                .leftUpperLeg, .leftLowerLeg, .leftFoot,
                .rightUpperLeg, .rightLowerLeg, .rightFoot,
                .leftUpperArm, .leftLowerArm, .leftHand,
                .rightUpperArm, .rightLowerArm, .rightHand,
            ]

            public init(bones: [HumanoidBone: HumanBone]) {
                self.bones = bones
            }

            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: AnyCodingKey.self)
                bones = try HumanoidBone.allCases.reduce(into: [:]) { bones, bone in
                    guard let key = AnyCodingKey(stringValue: bone.rawValue),
                          container.contains(key) else { return }
                    bones[bone] = try container.decode(HumanBone.self, forKey: key)
                }
                if let missing = Self.required.first(where: { bones[$0] == nil }) {
                    throw VRMError.keyNotFound("humanBones.\(missing.rawValue)")
                }
            }

            public struct HumanBone: Decodable, Sendable {
                public let node: Int
                public let extensions: JSONValue?
                public let extras: JSONValue?
            }
        }
    }

    struct FirstPerson: Decodable, Sendable {
        public let meshAnnotations: [MeshAnnotation]
        public let extensions: JSONValue?
        public let extras: JSONValue?

        private enum CodingKeys: String, CodingKey {
            case meshAnnotations, extensions, extras
        }

        // meshAnnotations is optional in practice, so decode it leniently.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            meshAnnotations = try container.decodeIfPresent([MeshAnnotation].self, forKey: .meshAnnotations) ?? []
            extensions = try container.decodeIfPresent(JSONValue.self, forKey: .extensions)
            extras = try container.decodeIfPresent(JSONValue.self, forKey: .extras)
        }
        
        public struct MeshAnnotation: Decodable, Sendable {
            public let type: FirstPersonType
            public let node: Int
            public let extensions: JSONValue?
            public let extras: JSONValue?
        }

        public enum FirstPersonType: String, Decodable, Sendable {
            case auto
            case both
            case thirdPersonOnly
            case firstPersonOnly
        }
    }

    struct LookAt: Decodable, Sendable {
        public let offsetFromHeadBone: SIMD3<Float>
        public let type: LookAtType?
        public let rangeMapHorizontalInner: LookAtRangeMap?
        public let rangeMapHorizontalOuter: LookAtRangeMap?
        public let rangeMapVerticalDown: LookAtRangeMap?
        public let rangeMapVerticalUp: LookAtRangeMap?
        public let extensions: JSONValue?
        public let extras: JSONValue?

        private enum CodingKeys: String, CodingKey {
            case offsetFromHeadBone, type, rangeMapHorizontalInner, rangeMapHorizontalOuter
            case rangeMapVerticalDown, rangeMapVerticalUp, extensions, extras
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            offsetFromHeadBone = try container.simd3(forKey: .offsetFromHeadBone, default: .zero)
            type = try container.decodeIfPresent(LookAtType.self, forKey: .type)
            rangeMapHorizontalInner = try container.decodeIfPresent(LookAtRangeMap.self, forKey: .rangeMapHorizontalInner)
            rangeMapHorizontalOuter = try container.decodeIfPresent(LookAtRangeMap.self, forKey: .rangeMapHorizontalOuter)
            rangeMapVerticalDown = try container.decodeIfPresent(LookAtRangeMap.self, forKey: .rangeMapVerticalDown)
            rangeMapVerticalUp = try container.decodeIfPresent(LookAtRangeMap.self, forKey: .rangeMapVerticalUp)
            extensions = try container.decodeIfPresent(JSONValue.self, forKey: .extensions)
            extras = try container.decodeIfPresent(JSONValue.self, forKey: .extras)
        }

        public enum LookAtType: String, Decodable, Sendable {
            case bone
            case expression
        }

        public struct LookAtRangeMap: Decodable, Sendable {
            public let inputMaxValue: Double
            public let outputScale: Double
            public let extensions: JSONValue?
            public let extras: JSONValue?
        }
    }
    
    struct Expressions: Decodable, Sendable {
        public let preset: Preset?
        /// The expressions the model names itself.
        public let custom: [String: Expression]?
        public let extensions: JSONValue?
        public let extras: JSONValue?

        public struct Preset: Decodable, Sendable {
            public let happy: Expression?
            public let angry: Expression?
            public let sad: Expression?
            public let relaxed: Expression?
            public let surprised: Expression?
            public let aa: Expression?
            public let ih: Expression?
            public let ou: Expression?
            public let ee: Expression?
            public let oh: Expression?
            public let blink: Expression?
            public let blinkLeft: Expression?
            public let blinkRight: Expression?
            public let lookUp: Expression?
            public let lookDown: Expression?
            public let lookLeft: Expression?
            public let lookRight: Expression?
            public let neutral: Expression?
        }

        public struct Expression: Decodable, Sendable {
            public let morphTargetBinds: [MorphTargetBind]?
            public let materialColorBinds: [MaterialColorBind]?
            public let textureTransformBinds: [TextureTransformBind]?
            public let isBinary: Bool?
            public let overrideBlink: ExpressionOverrideType?
            public let overrideLookAt: ExpressionOverrideType?
            public let overrideMouth: ExpressionOverrideType?
            public let extensions: JSONValue?
            public let extras: JSONValue?

            public struct MorphTargetBind: Decodable, Sendable {
                public let node: Int
                public let index: Int
                public let weight: Double
                public let extensions: JSONValue?
                public let extras: JSONValue?
            }

            public struct MaterialColorBind: Decodable, Sendable {
                public let material: Int
                public let type: MaterialColorType
                public let targetValue: SIMD4<Float>
                public let extensions: JSONValue?
                public let extras: JSONValue?

                private enum CodingKeys: String, CodingKey {
                    case material, type, targetValue, extensions, extras
                }

                public init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    material = try container.decode(Int.self, forKey: .material)
                    type = try container.decode(MaterialColorType.self, forKey: .type)
                    targetValue = try container.simd4(forKey: .targetValue, default: SIMD4<Float>(repeating: 1))
                    extensions = try container.decodeIfPresent(JSONValue.self, forKey: .extensions)
                    extras = try container.decodeIfPresent(JSONValue.self, forKey: .extras)
                }

                public enum MaterialColorType: String, Decodable, Sendable {
                    case color
                    case emissionColor
                    case shadeColor
                    case matcapColor
                    case rimColor
                    case outlineColor
                }
            }

            public struct TextureTransformBind: Decodable, Sendable {
                public let material: Int
                public let scale: SIMD2<Float>
                public let offset: SIMD2<Float>
                public let extensions: JSONValue?
                public let extras: JSONValue?

                private enum CodingKeys: String, CodingKey {
                    case material, scale, offset, extensions, extras
                }

                public init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    material = try container.decode(Int.self, forKey: .material)
                    scale = try container.simd2(forKey: .scale, default: 1)
                    offset = try container.simd2(forKey: .offset, default: 0)
                    extensions = try container.decodeIfPresent(JSONValue.self, forKey: .extensions)
                    extras = try container.decodeIfPresent(JSONValue.self, forKey: .extras)
                }
            }

            public enum ExpressionOverrideType: String, Decodable, Sendable {
                case none
                case block
                case blend
            }
        }
    }
}

extension VRM1 {
    public struct SpringBone: Decodable, Sendable {
        /// The `VRMC_springBone` spec versions this type models, which the extension
        /// carries rather than the model.
        public static func supports(specVersion: String?) -> Bool {
            specVersion == "1.0" || specVersion == "1.0-beta"
        }

        public let specVersion: String?
        public let colliders: [Collider]?
        public let colliderGroups: [ColliderGroup]?
        public let springs: [Spring]?
        public let extensions: JSONValue?
        public let extras: JSONValue?

        public struct Collider: Decodable, Sendable {
            public let node: Int
            public let shape: Shape
            public let extensions: JSONValue?
            public let extras: JSONValue?

            /// What a collider collides as. One stating neither shape would still collide,
            /// at whatever hit radius a joint brings.
            public enum Shape: Decodable, Sendable {
                case sphere(ColliderShapeSphere)
                case capsule(ColliderShapeCapsule)

                private enum CodingKeys: String, CodingKey {
                    case sphere, capsule
                }

                public init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    let shapes: [Shape] = [
                        try container.decodeIfPresent(ColliderShapeSphere.self, forKey: .sphere).map(Shape.sphere),
                        try container.decodeIfPresent(ColliderShapeCapsule.self, forKey: .capsule).map(Shape.capsule),
                    ].compactMap { $0 }
                    guard shapes.count == 1, let shape = shapes.first else {
                        throw VRMError._dataInconsistent(
                            "a VRMC_springBone collider is either a sphere or a capsule, and this one states "
                            + "neither or both"
                        )
                    }
                    self = shape
                }

                public struct ColliderShapeSphere: Decodable, Sendable {
                    public let offset: SIMD3<Float>
                    public let radius: Double

                    private enum CodingKeys: String, CodingKey {
                        case offset, radius
                    }

                    public init(from decoder: Decoder) throws {
                        let container = try decoder.container(keyedBy: CodingKeys.self)
                        offset = try container.simd3(forKey: .offset, default: .zero)
                        radius = try container.decodeIfPresent(Double.self, forKey: .radius) ?? 0
                    }
                }

                public struct ColliderShapeCapsule: Decodable, Sendable {
                    public let offset: SIMD3<Float>
                    public let radius: Double
                    public let tail: SIMD3<Float>

                    private enum CodingKeys: String, CodingKey {
                        case offset, radius, tail
                    }

                    public init(from decoder: Decoder) throws {
                        let container = try decoder.container(keyedBy: CodingKeys.self)
                        offset = try container.simd3(forKey: .offset, default: .zero)
                        radius = try container.decodeIfPresent(Double.self, forKey: .radius) ?? 0
                        tail = try container.simd3(forKey: .tail, default: .zero)
                    }
                }
            }
        }

        public struct ColliderGroup: Decodable, Sendable {
            public let colliders: [Int]
            public let extensions: JSONValue?
            public let extras: JSONValue?

            private enum CodingKeys: String, CodingKey {
                case colliders, extensions, extras
            }

            // UniVRM leaves out the colliders of a group that has none.
            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                colliders = try container.decodeIfPresent([Int].self, forKey: .colliders) ?? []
                extensions = try container.decodeIfPresent(JSONValue.self, forKey: .extensions)
                extras = try container.decodeIfPresent(JSONValue.self, forKey: .extras)
            }
        }

        public struct Spring: Decodable, Sendable {
            public let name: String?
            public let joints: [Joint]
            public let colliderGroups: [Int]?
            public let center: Int?
            public let extensions: JSONValue?
            public let extras: JSONValue?

            private enum CodingKeys: String, CodingKey {
                case name, joints, colliderGroups, center, extensions, extras
            }

            // UniVRM leaves out the joints of a spring that has none.
            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                name = try container.decodeIfPresent(String.self, forKey: .name)
                joints = try container.decodeIfPresent([Joint].self, forKey: .joints) ?? []
                colliderGroups = try container.decodeIfPresent([Int].self, forKey: .colliderGroups)
                center = try container.decodeIfPresent(Int.self, forKey: .center)
                extensions = try container.decodeIfPresent(JSONValue.self, forKey: .extensions)
                extras = try container.decodeIfPresent(JSONValue.self, forKey: .extras)
            }

            public struct Joint: Decodable, Sendable {
                public let node: Int
                public let hitRadius: Double?
                public let stiffness: Double?
                public let gravityPower: Double?
                public let gravityDir: SIMD3<Float>
                public let dragForce: Double?
                public let extensions: JSONValue?
                public let extras: JSONValue?

                private enum CodingKeys: String, CodingKey {
                    case node, hitRadius, stiffness, gravityPower, gravityDir, dragForce
                    case extensions, extras
                }

                public init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    node = try container.decode(Int.self, forKey: .node)
                    hitRadius = try container.decodeIfPresent(Double.self, forKey: .hitRadius)
                    stiffness = try container.decodeIfPresent(Double.self, forKey: .stiffness)
                    gravityPower = try container.decodeIfPresent(Double.self, forKey: .gravityPower)
                    gravityDir = try container.simd3(forKey: .gravityDir,
                                                     default: VRMSpringBoneDefaults.gravityDirection)
                    dragForce = try container.decodeIfPresent(Double.self, forKey: .dragForce)
                    extensions = try container.decodeIfPresent(JSONValue.self, forKey: .extensions)
                    extras = try container.decodeIfPresent(JSONValue.self, forKey: .extras)
                }
            }
        }
    }
}

private extension KeyedDecodingContainer {
    /// The value at `key`, or nil where it is absent or not a `T`.
    func valueIfReadable<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        try? decodeIfPresent(type, forKey: key)
    }
}
