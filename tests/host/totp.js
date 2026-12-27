// Prints the current code for an otpauth:// address, like an authenticator app.
const secret = new URL(process.argv[2]).searchParams.get("secret");
const bits = [...secret].map((c) => "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".indexOf(c).toString(2).padStart(5, "0")).join("");
const key = Buffer.from(bits.match(/.{8}/g).map((byte) => Number.parseInt(byte, 2)));
const counter = Buffer.alloc(8);
counter.writeBigUInt64BE(BigInt(Math.floor(Date.now() / 30000)));
const hash = require("node:crypto").createHmac("sha1", key).update(counter).digest();
const code = (hash.readUInt32BE(hash[19] & 15) & 0x7fffffff) % 1000000;
console.log(String(code).padStart(6, "0"));
