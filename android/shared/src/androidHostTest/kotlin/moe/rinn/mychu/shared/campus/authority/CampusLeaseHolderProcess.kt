package moe.rinn.mychu.shared.campus.authority

import java.io.File

/** Child-JVM helper used to prove the Android lease store's OS lock exclusion. */
object CampusLeaseHolderProcess {
    @JvmStatic
    fun main(args: Array<String>) {
        if (args.size != 2) {
            System.err.println("usage: CampusLeaseHolderProcess <dir> <leaseId>")
            kotlin.system.exitProcess(2)
        }
        val store = AndroidCampusAuthorityLeaseStore(File(args[0]))
        val acquired = store.tryAcquire(args[1])
        println(if (acquired) "ACQUIRED" else "DENIED")
        System.out.flush()
        if (!acquired) return
        try {
            // The parent holds the child open until it has observed exclusion.
            System.`in`.read()
        } finally {
            store.release(args[1])
        }
    }
}
