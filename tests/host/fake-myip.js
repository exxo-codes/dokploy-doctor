// Answers every DNS question with one A record from the documentation range.
// Dokploy asks 208.67.222.222 (OpenDNS) for its public address during the first
// sign-up and never gets past that step on a machine without internet access.
const socket = require("node:dgram").createSocket("udp4");
socket.on("message", (query, from) => {
	let end = 12;
	while (query[end] !== 0) end += query[end] + 1;
	const header = Buffer.from([query[0], query[1], 0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0]);
	const question = query.subarray(12, end + 5);
	const answer = Buffer.from([0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 203, 0, 113, 10]);
	socket.send(Buffer.concat([header, question, answer]), from.port, from.address);
});
socket.bind(53, "208.67.222.222");
