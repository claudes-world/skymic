"""Deterministic v1 fixtures. TEST ONLY. Variable-time X25519, never use with secrets."""
import hashlib
import hmac
import json
import struct


def x25519(secret, public=b'\x09' + bytes(31)):
    # RFC 7748 Montgomery ladder, test only.
    p = 2**255 - 19
    scalar = (int.from_bytes(secret, 'little') & (2**254 - 8)) | 2**254
    x = int.from_bytes(public, 'little') % 2**255
    a, b, c, d = 1, 0, x, 1
    for i in reversed(range(255)):
        bit = (scalar >> i) & 1
        if bit:
            a, b, c, d = c, d, a, b
        aa, bb = (a+b)**2 % p, (a-b)**2 % p
        e = aa - bb
        da, cb = (c-d)*(a+b), (c+d)*(a-b)
        c, d = (da+cb)**2 % p, x*(da-cb)**2 % p
        a, b = aa*bb % p, e*(aa+121665*e) % p
        if bit:
            a, b, c, d = c, d, a, b
    return (a * pow(b, p-2, p) % p).to_bytes(32, 'little')


def lp(data):
    return struct.pack('>H', len(data)) + data


def frame(t, data):
    return struct.pack('>IB', len(data)+1, t) + data


def sha(data):
    return hashlib.sha256(data).digest()


def mac(key, data):
    return hmac.digest(key, data, 'sha256')


def expand(key, info):
    return mac(key, info + b'\x01')


def vectors():
    pair, sig, code = b'MicLink-Pair-v1', b'MicLink-Sig-v1', b'0123456789AB'
    skI, skR = bytes(range(32)), bytes(range(32, 64))
    idI, idR, nI, nR, cn, sn = (bytes(range(i, i+16)) for i in range(64, 160, 16))
    epkI, epkR = x25519(skI), x25519(skR)
    I = idI + lp(b'iPad') + epkI + nI
    R = idR + lp(b'Mac') + epkR + nR
    Z = x25519(skI, epkR)
    assert Z == x25519(skR, epkI) and any(Z)
    TH = sha(lp(pair) + b'I' + I + b'R' + R)
    PRK = mac(sha(lp(pair) + code), Z)
    KcI, KcR, K = (expand(PRK, label+TH) for label in
                   (b'confirm I', b'confirm R', b'pairing key'))
    tagI = mac(KcI, TH)
    tagR = mac(KcR, TH+tagI)
    tagKR, tagKI = mac(K, b'key R'+TH), mac(K, b'key I'+TH)
    session = bytes.fromhex('00112233445546778899aabbccddeeff')
    sdp = b'v=0\r\ns=-\r\n'
    KIR, KRI = (expand(mac(sig, K), label) for label in (b'I to R', b'R to I'))
    body = session + lp(sdp)
    tagInput = lp(sig) + b'I\x12' + idI + idR + cn + sn + bytes(32) + body
    offerTag = mac(KIR, tagInput)
    fields = dict(pair=pair, sig=sig, code=code, skI=skI, skR=skR, idI=idI, idR=idR,
                  nI=nI, nR=nR, cn=cn, sn=sn, epkI=epkI, epkR=epkR, I=I, R=R,
                  Z=Z, TH=TH, PRK=PRK, KcI=KcI, KcR=KcR, K=K, tagI=tagI, tagR=tagR,
                  tagKI=tagKI, tagKR=tagKR, session=session, sdp=sdp, KIR=KIR,
                  KRI=KRI, body=body, tagInput=tagInput, offerTag=offerTag)
    fields.update(PairInit=frame(1, b'\x01'+I), PairResp=frame(2, R),
                  PairConfirmI=frame(3, tagI), PairConfirmR=frame(4, tagR+tagKR),
                  PairDone=frame(5, tagKI), Hello=frame(16, b'\x02'+idI+cn),
                  Challenge=frame(17, idR+sn), Offer=frame(18, body+offerTag))
    return {k: v.hex() for k, v in fields.items()}


if __name__ == '__main__':
    print(json.dumps(vectors(), indent=2, sort_keys=True))
