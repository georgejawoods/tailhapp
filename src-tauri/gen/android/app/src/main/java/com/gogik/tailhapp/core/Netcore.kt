package com.gogik.tailhapp.core

class Netcore {
    external fun startEngine(tunFd: Int, xrayJson: String, tsStateDir: String, tsAuthKey: String)
    external fun stopEngine()

    companion object {
        init {
            System.loadLibrary("netcore")
        }
    }
}