// The addresses that read as a sentence, such as use.cosmic.as/your-database: the same desktop and the same files, with
// another first scene. A scene says words and brings files; it runs nothing. publish.sh and serve.mjs read the names here.
//
// `title` is that of the browser's tab, `motd` what the terminal says at its start, `files` the samples it brings, once,
// and `next` the messages (hints.js) that come before the others.

export const SCENES = {
  'your-terminal': {title: 'cosmic as your terminal', motd: 'A whole machine, in one tab.\n\nType ls.\n\n',
    files: ['stars.csv', 'sky.tl', 'oops.tl', 'notes.tl'], next: ['repl', 'terminal']},
  'your-database': {title: 'cosmic as your database', motd: 'Every file here is a table.\n\nType: cosmic sql "SELECT name, magnitude FROM stars" stars.csv\n\n',
    files: ['stars.csv', 'notes.tl'], next: ['notes']},
  'your-tailnet-client': {title: 'cosmic as your tailnet client', motd: 'There are other machines out here. Some are yours.\n\nType: cosmic tailscale up\n\nThen: machines\n\n',
    files: [], next: ['serve']},
  'your-wireguard-client': {title: 'cosmic as your WireGuard client', motd: 'A private network, and no program to install.\n\nDrop a WireGuard config here, home.conf say. On a machine that reaches its Endpoint:\n\n  cosmic wireguard relay --token-file relay.token --origin https://use.cosmic.as ENDPOINT\n\nThen type: cosmic wireguard up home.conf --relay=wss://YOUR-RELAY/\n\n',
    files: [], next: ['lock']},
  'your-agent': {title: 'cosmic as your agent', motd: 'There is someone here who writes programs. They need a key.\n\nType: cosmic key openrouter (or anthropic, or openai)\n\nThen: cosmic agent chat\n\n',
    files: ['stars.csv', 'sky.tl'], next: ['lock']},
};

/** The first names of these addresses, which links still use. */
export const FORMER = {'a-terminal': 'your-terminal', 'a-database': 'your-database', 'a-tailnet-client': 'your-tailnet-client', 'a-wireguard-client': 'your-wireguard-client', 'an-agent': 'your-agent'};
