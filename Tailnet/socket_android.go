package main

// Go ignores SIGPIPE on the socket files it writes. Android callers that
// write directly to the descriptor use send with MSG_NOSIGNAL.
func suppressSocketSIGPIPE(_ int) {}
