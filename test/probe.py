# Sends an ssh-agent REQUEST_IDENTITIES (11) to the relay on host.docker.internal:<port> and exits 0 only on an
# IDENTITIES_ANSWER (12). Mode: cert (TLS with this sandbox's client certificate), nocert (TLS without one), plain.
import socket
import ssl
import sys

port = int(sys.argv[1])
mode = sys.argv[2]
connection = socket.create_connection(('host.docker.internal', port), 5)
if mode != 'plain':
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    if mode == 'cert':
        context.load_cert_chain('/mnt/sbx/scoped-ssh-agent/client.crt', '/mnt/sbx/scoped-ssh-agent/client.key')
    connection = context.wrap_socket(connection)
connection.settimeout(5)
connection.sendall(bytes([0, 0, 0, 1, 11]))
try:
    answer = connection.recv(5)
except Exception as error:
    sys.exit(f'refused: {error!r}')
print(answer)
sys.exit(0 if answer[4:5] == bytes([12]) else f'refused: {answer!r}')
