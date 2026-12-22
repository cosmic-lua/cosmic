--- Proves [`cosmic.tailnet.wireguard.noise`] against vectors wireguard-go
--- (github.com/tailscale/wireguard-go v0.0.0-20261214192152-a5278373c5e5)
--- emitted from its own noise-protocol.go and cookie.go, with fixed
--- static keys: each side's messages, given the ephemeral keys, indices
--- and timestamp it drew, are byte for byte the same, each side reads the
--- other's, and both arrive at the same transport keys. The hybrid
--- response is read but not made again, since Go drew its ML-KEM
--- encapsulation's randomness.

local Codec = require("cosmic.codec")
local Key = require("cosmic.key")
local Noise = require("cosmic.tailnet.wireguard.noise")

local function unhex(hex: string): string
  return (assert(Codec.unhex(hex)))
end

--- One handshake's vector, in hex.
local record Vector
  psk?: string
  initiator_static: string
  responder_static: string
  initiator_public: string
  responder_public: string
  initiator_ephemeral: string
  initiator_kem_seed?: string
  initiator_index: integer
  timestamp: string
  initiation: string
  initiation_hash: string
  initiation_chaining_key: string
  responder_ephemeral: string
  responder_index: integer
  response: string
  initiator_send: string
  initiator_receive: string
  transport_0: string
  transport_1: string
end

local VECTORS <const>: {string: Vector} = {
  plain = {
    initiator_static = "101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e6f",
    responder_static = "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e5f",
    initiator_public = "d89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66",
    responder_public = "493e82fc74464a59268817623d2053c5eb8e2cc4a988b4fee179ec6b010d531d",
    initiator_ephemeral = "a8fca77286015ec24861aac04906dddf8de27301da46619d7008ff2684df4141",
    initiator_index = 251802048,
    timestamp = "400000006b27007311000000",
    initiation =
      "01000000c031020fc37941120bd6c72ee6d4b4e292ea4fa7edba5459467fbe402c706f879f63517d" ..
      "4eb0752ff0383350a1ffe746117f2fee4e207d1144289263e748226b11b59e38b4bb10e6cb2d0dec" ..
      "5cd13699c59c448aeb40f60cdf51ed59768e97bcf91da89f9caf8d2045c93428e20ae0750ce2c93c" ..
      "99806818f74bf5403c228d6400000000000000000000000000000000",
    initiation_hash = "c50515131606222ff68e79251c6b2d754d025505846018b965223ecff0c4d6e5",
    initiation_chaining_key = "952044c81cdb541035a1faf1b54a7e2128790201987f7366df988cfe40a2420e",
    responder_ephemeral = "28bef5488ace7209a0d3264d7afa83a6da333bb7a726ce7b831f53d8e74f9975",
    responder_index = 4158005399,
    response =
      "020000009720d6f7c031020fa8327850853eff95296b2cc62346e7458e4d04070d035109cd432b29" ..
      "fcd85b495b1ec8100ba71351c00126ca16c29ee37751894693881875bb5cc9c358113e6b00000000" ..
      "000000000000000000000000",
    initiator_send = "5cf55ec87703b3a704bafda90cb032753137ad446e2cb4caf7704897757d90af",
    initiator_receive = "ce4735c9ea2bb77cb69a2ca147ea14bd247379370a5d6334bb2345fbb700c8a7",
    transport_0 =
      "040000009720d6f70000000000000000be24ba3bceac8a8106f2753ee39e52b14f546e9dca20905d" ..
      "11dd887b85a8ca9d76de920677097d0cf754cd2820d6e544",
    transport_1 = "040000009720d6f701000000000000000bcab7efb683ea90deae1eb2e2c1de24",
  },
  psk = {
    psk = "a0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebf",
    initiator_static = "101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e6f",
    responder_static = "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e5f",
    initiator_public = "d89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66",
    responder_public = "493e82fc74464a59268817623d2053c5eb8e2cc4a988b4fee179ec6b010d531d",
    initiator_ephemeral = "c08bfc4e6393e7642a77dc5a01e4f4f2936586214695ea56ec3ecb8300858c7b",
    initiator_index = 1206901820,
    timestamp = "400000006b27007311000000",
    initiation =
      "010000003cdcef473eac5a22186b7623ecafa6e2d413a0d8778b285984e376393a1ceddf8def0236" ..
      "9f24b528e30aa17659d46fbd780ef2f78059f5c67c416f62c562ee815e9f149122acbead21ae802e" ..
      "6bc7705d2896c67701f52306f1c58d27b5eeecd00884cb12de8a1d636653060627d056936c454ffd" ..
      "d9ff3358f6047c138cd83afa00000000000000000000000000000000",
    initiation_hash = "b1ab545256a4f6a12e69b466c331c6aa69effc07e9da488e80623994962b53e5",
    initiation_chaining_key = "dab48f53f8b435d2ebe677471a367791ab436ab3a30e959abe1452bc24141028",
    responder_ephemeral = "2006a031a91a71988262d03428a21edbc1f224e800488283a8d1b789485dff77",
    responder_index = 2060703452,
    response =
      "02000000dcd6d37a3cdcef47ac1e1debf46c63d074b29acd1ec7bbea73bc9cf7926d68387011d39a" ..
      "79aef1488fc79b13af1d987b2199bda241328d946965dc6b3ebde395b81eb6c7670be15b00000000" ..
      "000000000000000000000000",
    initiator_send = "9ab5ab213dc0ddd95f99cef315d0dec92edaeb301cf16dc1bc0df1b22d0c4d79",
    initiator_receive = "6fbbfdab7c11778c6e51b7ba22ca26cfe165da979b3b9ca3af41b0a624f70970",
    transport_0 =
      "04000000dcd6d37a0000000000000000ee2fe80141565b1992e45df43966e055c7a4c728b4dd7d80" ..
      "ae7724e40eaf64a721c69fd55e404b5057af9f722ca56d1d",
    transport_1 = "04000000dcd6d37a0100000000000000081568c93de3eca9742bb14d844325cf",
  },
  hybrid = {
    initiator_static = "101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e6f",
    responder_static = "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e5f",
    initiator_public = "d89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66",
    responder_public = "493e82fc74464a59268817623d2053c5eb8e2cc4a988b4fee179ec6b010d531d",
    initiator_ephemeral = "0871983b8ea1a3a7a7f98a177aea55dc50b3dd4067aa6eeeeb4380ea0e768247",
    initiator_kem_seed =
      "05b812346df02529b9cd8d52e94f1484e6214ba3c8418ea8e5770b1bfd68b46ae280c3c1c6c3bfe3" ..
      "8069682a5edc9928530c9018d8bd657c6e7057281fabf69b",
    initiator_index = 553779517,
    timestamp = "400000006b27007312000000",
    initiation =
      "010000003d0102212f812546cdcfcb2882c8f08fa530fc22d4d47ce72eb7b00e51288a5a531fbd0c" ..
      "9917d7856778b3b3b4dd8f891ff0ecffd62a9be4fcd14e5695977a0e4cb929a3f4d7fc8f6b9486ec" ..
      "1539d848f030f42c1297e922974242037fbdd169dc8a4f345194f2376a4aa5e64ae889b8cde0de63" ..
      "16f587d77931a8c5a7a448c1b267a82d985cb9e18ba8512b4ee1a90ad34e632fb86ca1b1c10f9a72" ..
      "419925a8b125de8ff944743251c055b77d9afe951dc853f90b11f245ff1e31f2cb20f6e0e25bd884" ..
      "5fa8c0360c8e1e5ca651ab98c62d9405cf7fa58dcd5358e60256b2cc690e60e574d61be89ccfbd1a" ..
      "a450c89d2a17c9ff1c5496c735978d6f6d4823742dfe3757a69110901d39882544d7e0bc603f82ca" ..
      "509a01f71aefea59e4d6c2c863344ea5228a08ecd99d8791cc8a3508490c81a878c28865e0c55b36" ..
      "c5c09e34f43cff3e4c7a56d113f7b4a518a623761742229b3a19ebe8307039697d14e39ac8738cc3" ..
      "df53a3d9cb7b0eb6047ec1a6daeb0dc3c23c4bf83a02eed43d9b0818d123a6d553c29573c162498e" ..
      "6a855202185efff5f425a11c248b11938414f37fadfc4a179a5e3dc9f11f50ae2fc505c005e90886" ..
      "aa12fe3a8223901b79211b2a5b3e865653ef4149e29c06f00a3894440bbf1e8d5450e0d3c61b3105" ..
      "caccc675dcf92b3b4dd9f3a5e4536661037f548265a88ee8c4ff61866a5caf6103af4c5bcc699395" ..
      "d10358caf04b503eea8a77106878b7890705e08d7846b527c5b5f0575cc4d66a56c05d1b2d269dcf" ..
      "e00e64ddbc5eb88488e8bc1107bc259774f07b46eae6ec7ae30461a8299d706d73f6c7c31c4e0eba" ..
      "4cb885dcefe79b14f1163c533e5c20fdb592e9bc87c29638e5313d71d5e9456027141cb6ba62d677" ..
      "3fc8353dc0a13b15558c9fe1ac9b8818ecffaff9f0fe95e7974ea4524f14e71e204628b1d9a00649" ..
      "040aa0bb2bd1577d2e7ecd7abc952b52aa34e2544252067cc6f13fed5dcf3e0c6798ef5de681edcb" ..
      "f5d5045c11c8cce90947b7ce3b87ff76c2fafcf267d07f685196618551dff14773f9a766a31657d2" ..
      "4f668d9ed320688ace6f65397794bd1bc5ac1f32d7e14537750cbefa439b131da36912400c2d04d0" ..
      "597add62af3baad0c168c1f17b07a5159733d46410a47c5db6c70bd51cbf71c28e713baaadae19af" ..
      "7b1990aa86fc8e561df43f2642bf511daf5945c7130c9b4a9478c4d05cae59c2d4198f7779b799dd" ..
      "995c236305a05a0663359eba6c5e743b97fc30eebb4056db6ae4271c79eedc881ea7e68ef4d722b4" ..
      "81ad1dd78f1ff3ac7923b89acaf5f279e19362bfdc2f89089575008fae299116ed9bd4e34f84dba8" ..
      "87109a073126e33d5c48489b87aeea65b2178c6a98e4f945f51da133df6e507f7089fd2f29266899" ..
      "cd0d4886d5fb57596a5375a05950348ee60d2177209f2d18ed50d7d4f6973255b81bb22132316b9b" ..
      "7b24445074416347cd12d778d4fba81b9e0c8bba32f5e1d03017ef61571fcd132a28a9111ec0aca9" ..
      "c4da4e27b9803c944ac353f839ee95991aa7f64dfa46838abff89392da68a66157bef30bb6c8a14d" ..
      "8a51ec03dbc74d38fc110daa03a5229df622d3ed6bb4b532d43ffaef543d57044fca98935000c564" ..
      "675e5cdb2c86b2253b14d1e2f8387addc4d0efc953bb3bcfc0869894ad6f0fc1d82f59e990a08982" ..
      "913b0eee2b09be7cb1a29042083f9505273e69b14926c55158fa8a6cfc5e43b1f04abc58927a5bdc" ..
      "eeef0d12d6c887228e2c6606b5bfd8b0fc8028db57bc3205f6e7163e9f90f9226674af16f10a89aa" ..
      "f95bfa7088af2e5f5a5699c3742bbe27218d29407f5e5603c30c5f9b38ee79a438cbdc31dd2a2515" ..
      "aa8d2b111ee2ccc02839718600000000000000000000000000000000",
    initiation_hash = "11a6f6bd223017fa6965d496ab966e28c067b37e8c78f2f4c87de2681b259cd0",
    initiation_chaining_key = "96fabb9d3a61c18a78c6e45ff2c8856908ffb445a0ca232bb306ca28992cb43e",
    responder_ephemeral = "704fa487e18c58e7e600d9093b1a01c6f3090b41ab49937e7e70e0c4cb8a8a42",
    responder_index = 3888335863,
    response =
      "02000000f74bc3e73d010221b3fe2e74ecef0343ac218c71b2111b278f16c9a1cc709eb7002d6d17" ..
      "8e6fbb0d6b8158b8bf6a3bacc074e8fc80145427c0898f0dac5e7897ae5c402d8fa631f3320e8132" ..
      "7b68b1ae31d8b088e8d786b7ed7539917061d209d0f29f1f57f04d50d0d3b4a2cd17d589a2782732" ..
      "cf248eff90084d9bbf887783a060a6f0043a3ec6da209b4c29a54eb2b68ea56fa27f41a06fdadca9" ..
      "0ff5074023cf9266398335eb6c9b4d70c039fa61036adcb49749725d2746749246bb1ccaaf852599" ..
      "c81e7c1de53d6ef8f0c8de797fc260a69d3b23831ccccf83090c36f3ef91c3c6e730c351dcf3c02f" ..
      "f427171e96b443fa0ab1184bd07f964a320d30cf24a9cd102f795befdc62ae84d102e0e6c4f3b758" ..
      "b851101a068416ae8a6674c33eab482083675bb3da94438648f3ae179329d7fe2aab2b7b0e1b4eec" ..
      "5437bd560932db2e2548bb827897c98b0126f1e9f775f11b34bc5cbd8b3fb38d018fd4130b14ee16" ..
      "556f5f41116ca75a54bde8abfd2e507384e46a656b620c8aead43e52a8df72cc584f71d8c88c847b" ..
      "e38940a3dd2e3d009e18af3672238a3c721c843f9cb0ff85fc12ae301fac93722b63c50b3d08fc44" ..
      "c00c8d84278b088f6c689ec20f83d8bbe2ce6d1b738daadba148f3aa14a52b8d3407ad28e99cdebe" ..
      "41273264b4d7293b5343478e197697eefac72aeb7142f03622432be1a5ec74d1d774de42e5bc3a1d" ..
      "9cb52e58438d5e98263dd89a2f6f0f17e6071963930f643405b27dd51cdc9b6932e8f4452fa8c9f1" ..
      "b9fb95677db8ebde1e400ed5c427d67c6a8cda847521139eab91698741b289cc8ffd621b1b130a60" ..
      "ac431d5ff1096e7920bec791c2a93a22803b50362560d18f384a522eeeec66841b0fe7805d1b0687" ..
      "20775448381d0c101f3b780381850d8914c1542a11fac0fdfd330ee21f2e7f17f1bcd82840756d74" ..
      "8ff44982d34b7e79d5fc23877aaa7e71b99aec05295622f153540d291e8510d230ddee761ebb0d6a" ..
      "79a7c1c04c32d2df5e7b179c465f534ec518f60e481f99c292c689da19d8f5d904dd4c64ceb8514b" ..
      "baf8a40914a08eb0fddaf2af8134664ea56928fab38ad2efb9487b7f433db770cfe4171635f20608" ..
      "d0187eccd1fe12f84281c1e8d866bb4c7c7be28f10baf9fdff1766f77c53e1394a1a6d5b7299150d" ..
      "a4efaa535354666281d9ef18a11fd90b8e85e03ea5ddf9d6b0d329a279df6b6813f08c559a71d503" ..
      "33270f8ebb815f3337893a45b27aa37dbd948a0d7eb7ffb31d601282a627c8f0aa53767bf7bf9a48" ..
      "ee972189ceb9ac576711348153c5c560d3851c46fcfa543d24762372e125550398332a0ca250da13" ..
      "d0aaf02dd422946f830187cbcfbee2ba298bd990bf919f0b143708c1361e8c79a3e23483d4da76b0" ..
      "2e877726aa3bec6f8b976f3441ad684f667df187761d727c9cdf4c6a7c005a3c48b9860b4a6830c3" ..
      "4792e4f10ab749a428d449542834a932cb3414f3567be29c567a9c2afbf890638d63472b3c5b83a4" ..
      "0252673d7e82c9be5d5e2ca17bdb6798a018662ca4fcdf99f1976ac5e94c415eb76be1d03b642817" ..
      "bb613c6ff908b2f8af4d7fcff6b1063a8bd2594bb75a3e5a5ae1f77d7d5015fb67f5784fac1ab6ca" ..
      "4d533bb85b86010d86d3dece2291f6ad261061c800000000000000000000000000000000",
    initiator_send = "33706670a013230cbb1a879bb5ed1f899a931745f9b75b6108965622c2b83a3a",
    initiator_receive = "8c26354622a5f3d1bfb297aeadbd9c31bc96fa33aa8ef2d9a400901d1fbf24f1",
    transport_0 =
      "04000000f74bc3e700000000000000008e0a2e0878fd82f34064d339b0deedd236b6f72efd299d43" ..
      "e04ca5418b0732f250b659c64389c3bda177c56657288877",
    transport_1 = "04000000f74bc3e70100000000000000cbb30842a9ed90ebda291f653fd565a5",
  },
}

--- A cookie reply to an initiation from 192.0.2.1:51820 (Go's
--- `netip.AddrPort.MarshalBinary`), and the initiation sent after it.
local COOKIE <const> = {
  initiator_static = "101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e6f",
  responder_static = "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e5f",
  initiator_public = "d89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66",
  responder_public = "493e82fc74464a59268817623d2053c5eb8e2cc4a988b4fee179ec6b010d531d",
  initiation =
    "01000000f5595ceafe7f37488cbe9954b96ed6d54c2a88b9e5d4297c0d5dd61a45fce77b6265a708" ..
    "43d61a6f0fd8b593ce734f1235ae1e528ddfdcefca26d5b9906a715148af64346832a994eea08811" ..
    "8a63ac40214b33e18251cfce04383a74a97b0ca6652ebe8af4db968486dccd4a645b4d7b2d88fa7f" ..
    "b992872a34218afe2932c44c00000000000000000000000000000000",
  source = "c00002016cca",
  secret = "fd0b651f7dbb87338d2003bba072f5dc318b4f04ef10261c465562b5e3c60aed",
  nonce = "6faad15bbcddc99d735ccc7def76d37e8ed23e69937c4489",
  reply =
    "03000000f5595cea6faad15bbcddc99d735ccc7def76d37e8ed23e69937c4489b3e83e8ffffb9f9b" ..
    "425b7dc8cb88d4ff63c308214dd876a9814c9adf62ce43f1",
  cookie = "00fe1c9a403cbcce39a0bb85ef82eba2",
  second_initiation =
    "010000000a57f31fd4a19e308271c87c8e21387a167fc6b71dc05c57a3943a592f7a61ee64ac2519" ..
    "74daed1cdd4bd0e49f5e7b058708fc96f7f4d5aff65cfc14d7549850e5bc6c0eda7cbc72fcea079b" ..
    "5d061f3516fdf5301a45e3833306f6128ee16801fb2d34aef933b476a50fcbbb494822438b94958f" ..
    "5baa1e577bba7b5e4c1fdf16701706eef2bef22b87c5f4cd1d93cc44",
}

local function x25519(hex: string): Key.Secret
  return (assert(Key.secret("x25519", unhex(hex))))
end

local function psk_of(v: Vector): string
  if v.psk == nil then return string.rep("\0", 32) end
  return unhex(v.psk!)
end

local function kem_of(v: Vector): Key.Secret?
  if v.initiator_kem_seed == nil then return nil end
  return (assert(Key.secret("ml-kem-768", unhex(v.initiator_kem_seed!))))
end

--- The initiator's state after it makes the vector's initiation, which
--- it checks.
local function initiate(v: Vector): Noise.Handshake
  local static = x25519(v.initiator_static)
  assert(Codec.hex(static.public.bytes) == v.initiator_public)
  local remote = unhex(v.responder_public)
  local message, state = Noise.initiation({
    static = static, remote_static = remote, static_static = assert(Noise.static_static(static, remote)),
    ephemeral = x25519(v.initiator_ephemeral), index = v.initiator_index, timestamp = unhex(v.timestamp),
    kem = kem_of(v),
  })
  assert(message ~= nil, state)
  local sealed = Noise.add_macs(message, Noise.mac1_key(remote))
  assert(Codec.hex(sealed) == v.initiation)
  return state
end

local function check_initiator(name: string)
  local v = VECTORS[name]!
  local state = initiate(v)
  assert(Codec.hex(state.state.hash) == v.initiation_hash)
  assert(Codec.hex(state.state.chaining_key) == v.initiation_chaining_key)
  local response = unhex(v.response)
  assert(Noise.check_mac1(response, Noise.mac1_key(unhex(v.initiator_public))))
  assert(Noise.read_response(state, x25519(v.initiator_static), response, psk_of(v)))
  assert(state.remote_index == v.responder_index)
  local send, receive = Noise.keys(state)
  assert(Codec.hex(send) == v.initiator_send and Codec.hex(receive) == v.initiator_receive)
  -- A wrong preshared key fails the response's empty payload, and leaves
  -- the state for the right one.
  local again = initiate(v)
  local ok, why = Noise.read_response(again, x25519(v.initiator_static), response, string.rep("\1", 32))
  assert(ok == nil and why == "the response does not authenticate")
  assert(Noise.read_response(again, x25519(v.initiator_static), response, psk_of(v)))
end

local function check_responder(name: string, make_response: boolean)
  local v = VECTORS[name]!
  local static = x25519(v.responder_static)
  local initiation = unhex(v.initiation)
  assert(Noise.check_mac1(initiation, Noise.mac1_key(static.public.bytes)))
  local state = assert(Noise.read_initiation(static, initiation))
  assert(Codec.hex(state.remote_static!) == v.initiator_public)
  assert(state.remote_index == v.initiator_index)
  local static_static = assert(Noise.static_static(static, state.remote_static!))
  local timestamp = assert(Noise.finish_initiation(state, initiation, static_static))
  assert(Codec.hex(timestamp) == v.timestamp)
  assert(Codec.hex(state.state.hash) == v.initiation_hash)
  assert(Codec.hex(state.state.chaining_key) == v.initiation_chaining_key)
  if not make_response then return end
  local message = assert(Noise.response(state, {
    ephemeral = x25519(v.responder_ephemeral), index = v.responder_index, psk = psk_of(v),
  }))
  assert(Codec.hex((Noise.add_macs(message, Noise.mac1_key(unhex(v.initiator_public))))) == v.response)
  local receive, send = Noise.keys(state)
  assert(Codec.hex(send) == v.initiator_receive and Codec.hex(receive) == v.initiator_send)
end

local function test_an_initiation_and_a_response_match_wireguard_go()
  check_initiator("plain")
  check_responder("plain", true)
end

local function test_a_preshared_key_is_mixed_in_as_wireguard_go_mixes_it()
  check_initiator("psk")
  check_responder("psk", true)
end

local function test_a_hybrid_handshake_matches_wireguard_go()
  check_initiator("hybrid")
  check_responder("hybrid", false)
  assert(#unhex(VECTORS["hybrid"]!.initiation) == Noise.HYBRID_INITIATION_SIZE)
  assert(#unhex(VECTORS["hybrid"]!.response) == Noise.HYBRID_RESPONSE_SIZE)
end

local function test_a_hybrid_response_made_here_is_read_by_its_initiator()
  local v = VECTORS["hybrid"]!
  local initiator = initiate(v)
  local static = x25519(v.responder_static)
  local initiation = unhex(v.initiation)
  local state = assert(Noise.read_initiation(static, initiation))
  assert(Noise.finish_initiation(state, initiation, assert(Noise.static_static(static, state.remote_static!))))
  local message = assert(Noise.response(state, {
    ephemeral = Key.generate("x25519"), index = 7, psk = string.rep("\0", 32),
  }))
  assert(#message == Noise.HYBRID_RESPONSE_SIZE)
  assert(Noise.read_response(initiator, x25519(v.initiator_static), message, string.rep("\0", 32)))
  assert(initiator.state.chaining_key == state.state.chaining_key)
end

local function test_a_transport_message_matches_wireguard_go()
  local v = VECTORS["plain"]!
  local send = unhex(v.initiator_send)
  local payload = "wireguard vector packet"
  local padded = payload .. string.rep("\0", Noise.padding(#payload, 1280))
  assert(#padded == 32)
  assert(Codec.hex(Noise.transport(send, v.responder_index, 0, padded)) == v.transport_0)
  assert(Codec.hex(Noise.transport(send, v.responder_index, 1, "")) == v.transport_1)
  local plain, counter = Noise.open_transport(send, unhex(v.transport_0))
  assert(plain == padded and counter == 0)
  assert(Noise.receiver(unhex(v.transport_1)) == v.responder_index)
  assert(Noise.open_transport(unhex(v.initiator_receive), unhex(v.transport_0)) == nil)
end

local function test_a_tampered_initiation_fails_to_open()
  local v = VECTORS["plain"]!
  local initiation = unhex(v.initiation)
  local static = x25519(v.responder_static)
  local flipped = initiation:sub(1, 50) .. string.char(string.byte(initiation, 51)! ~ 1) .. initiation:sub(52)
  assert(not Noise.check_mac1(flipped, Noise.mac1_key(static.public.bytes)))
  local state, why = Noise.read_initiation(static, flipped)
  assert(state == nil and why == "the static key does not open")
  -- Another responder's key opens nothing.
  local other = Key.generate("x25519")
  assert(Noise.read_initiation(other, initiation) == nil)
end

--- A step of the answering side that fails leaves the handshake for one
--- that does not.
local function test_a_failed_step_of_the_responder_leaves_the_handshake()
  local v = VECTORS["plain"]!
  local static = x25519(v.responder_static)
  local initiation = unhex(v.initiation)
  local state = assert(Noise.read_initiation(static, initiation))
  local static_static = assert(Noise.static_static(static, state.remote_static!))
  -- The sealed timestamp's last byte, before the two macs.
  local at = #initiation - 32
  local flipped = initiation:sub(1, at - 1) .. string.char(string.byte(initiation, at)! ~ 1) .. initiation:sub(at + 1)
  local got, why = Noise.finish_initiation(state, flipped, static_static)
  assert(got == nil and why == "the timestamp does not open")
  assert(Codec.hex(assert(Noise.finish_initiation(state, initiation, static_static))) == v.timestamp)
  local input: Noise.ResponseInput = {
    ephemeral = x25519(v.responder_ephemeral), index = v.responder_index, psk = psk_of(v),
  }
  local remote = state.remote_ephemeral
  state.remote_ephemeral = string.rep("\0", 32)
  assert(Noise.response(state, input) == nil, "a key of low order is answered")
  state.remote_ephemeral = remote
  local message = assert(Noise.response(state, input))
  assert(Codec.hex((Noise.add_macs(message, Noise.mac1_key(unhex(v.initiator_public))))) == v.response)
end

local function test_a_cookie_reply_and_mac2_match_wireguard_go()
  local responder = unhex(COOKIE.responder_public)
  local initiation = unhex(COOKIE.initiation)
  local source = unhex(COOKIE.source)
  local cookie = Noise.cookie(unhex(COOKIE.secret), source)
  assert(Codec.hex(cookie) == COOKIE.cookie)
  local receiver = string.unpack("<I4", initiation, 5)
  local reply = Noise.cookie_reply(initiation, receiver, Noise.cookie_key(responder), cookie, unhex(COOKIE.nonce))
  assert(Codec.hex(reply) == COOKIE.reply)
  local mac1 = initiation:sub(#initiation - 31, #initiation - 16)
  assert(Noise.open_cookie(reply, Noise.cookie_key(responder), mac1) == cookie)
  assert(Noise.open_cookie(reply, Noise.cookie_key(responder), string.rep("\0", 16)) == nil)
  local second = unhex(COOKIE.second_initiation)
  assert(Noise.check_mac2(second, cookie))
  assert(not Noise.check_mac2(initiation, cookie))
  local blank = second:sub(1, #second - 32) .. string.rep("\0", 32)
  assert(Noise.add_macs(blank, Noise.mac1_key(responder), cookie) == second)
end

local function test_tai64n_cuts_nanoseconds_as_wireguard_go_does()
  -- Go's tai64n.stamp(time.Unix(1700000000, 123456789)).
  assert(Codec.hex(Noise.tai64n(1700000000 * 1000000000 + 123456789)) == "400000006553f10a07000000")
  assert(Codec.hex(Noise.tai64n(0)) == "400000000000000a00000000")
end

local function test_padding_rounds_to_16_but_not_past_the_mtu()
  assert(Noise.padding(0, 1280) == 0)
  assert(Noise.padding(1, 1280) == 15)
  assert(Noise.padding(16, 1280) == 0)
  assert(Noise.padding(1275, 1280) == 5)
  assert(Noise.padding(1279, 1280) == 1)
  assert(Noise.padding(1281, 1280) == 15)
end

local function test_the_retry_bit_is_read_apart_from_the_type()
  local kind, retry = Noise.kind(string.pack("<I4", 0x80000001))
  assert(kind == Noise.INITIATION and retry == true)
  assert(Noise.kind("abc") == nil)
end

local function test_a_hybrid_response_echoes_the_retry_bit_of_its_initiation()
  local v = VECTORS["hybrid"]!
  local initiator = x25519(v.initiator_static)
  local static = x25519(v.responder_static)
  local function respond(retry: boolean): string
    local initiation = assert(Noise.initiation({
      static = initiator, remote_static = static.public.bytes,
      static_static = assert(Noise.static_static(initiator, static.public.bytes)),
      ephemeral = x25519(v.initiator_ephemeral), index = 1, timestamp = unhex(v.timestamp), kem = kem_of(v),
      retry = retry,
    }))
    local _, retried = Noise.kind(initiation)
    assert(retried == retry)
    local state = assert(Noise.read_initiation(static, initiation))
    assert(state.retry == retry)
    assert(Noise.finish_initiation(state, initiation, assert(Noise.static_static(static, state.remote_static!))))
    return assert(Noise.response(state, { ephemeral = x25519(v.responder_ephemeral), index = 2, psk = psk_of(v) }))
  end
  local kind, retry = Noise.kind(respond(true))
  assert(kind == Noise.RESPONSE and retry == true)
  local _, plain = Noise.kind(respond(false))
  assert(plain == false)
end

local function test_receiver_is_nil_for_a_message_too_short_to_hold_it()
  assert(Noise.receiver("abc") == nil)
  assert(Noise.receiver(string.pack("<I4I2", Noise.TRANSPORT, 7)) == nil)
  assert(Noise.receiver(string.pack("<I4I4I2", Noise.RESPONSE, 7, 9)) == nil)
  assert(Noise.receiver(string.pack("<I4I4", Noise.TRANSPORT, 7)) == 7)
  assert(Noise.receiver(string.pack("<I4I4I4", Noise.RESPONSE, 7, 9)) == 9)
end
