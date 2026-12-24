// The addresses that read as a sentence, such as use.cosmic.as/a-database: the same desktop and the same files, with
// another first scene. A scene says words and brings files; it runs nothing. publish.sh and serve.mjs read the names here.
//
// `title` is that of the browser's tab, `motd` what the terminal says at its start, `files` the samples it brings, once,
// and `next` the messages (hints.js) that come before the others.

export const SCENES = {
  'a-terminal': {title: 'cosmic, as a terminal', motd: 'A whole machine, in one tab.\n\nType ls.\n\n',
    files: ['stars.csv', 'sky.tl', 'oops.tl', 'notes.tl'], next: ['repl', 'terminal']},
  'a-database': {title: 'cosmic, as a database', motd: 'Every file here is a table.\n\nType: cosmic sql "SELECT name, magnitude FROM stars" stars.csv\n\n',
    files: ['stars.csv', 'notes.tl'], next: ['notes']},
  'a-tailnet-client': {title: 'cosmic, as a tailnet client', motd: 'There are other machines out here. Some are yours.\n\nType: cosmic tailscale up\n\nThen: machines\n\n',
    files: [], next: ['serve']},
  'a-wireguard-client': {title: 'cosmic, as a WireGuard client', motd: 'A private network, and no program to install.\n\nDrop a WireGuard config here, home.conf say. On a machine that reaches its Endpoint:\n\n  cosmic wireguard relay --token-file relay.token --origin https://use.cosmic.as ENDPOINT\n\nThen type: cosmic wireguard up home.conf --relay=wss://YOUR-RELAY/\n\n',
    files: [], next: ['lock']},
  'an-agent': {title: 'cosmic, as an agent', motd: 'There is someone here who writes programs. They need a key.\n\nType: cosmic key openrouter (or anthropic, or openai)\n\nThen: cosmic agent chat\n\n',
    files: ['stars.csv', 'sky.tl'], next: ['lock']},
};
