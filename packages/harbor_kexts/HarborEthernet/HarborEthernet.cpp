// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#include <IOKit/IODeviceTreeSupport.h>
#include <IOKit/IOKitKeys.h>
#include <IOKit/IOLib.h>
#include <IOKit/network/IONetworkMedium.h>
#include <IOKit/network/IOOutputQueue.h>
#include <libkern/OSByteOrder.h>
#include <sys/kpi_mbuf.h>

#include "HarborEthernet.h"

OSDefineMetaClassAndStructors(HarborEthernet, IOEthernetController)

#define MDC_HZ        2500000
#define POLL_MS       1
#define IRQ_POLL_MS   100
#define LINK_MS       1000
#define STOP_US       100000
#define MDIO_US       10000
#define PHY_RESET_US  600000
#define PHY_HOLD_US   1000000
#define TX_STUCK_MS   2000
#define RESTART_LIMIT 3
#define MAX_FRAME     1518
#define MIN_FRAME     14
#define DMA_MASK      0x00000000FFFFF000ULL
#define IRQ_MASK      HARBOR_ETH_INT_ALL

// IEEE 802.3 clause 22 registers and bits.
#define MII_BMCR          0
#define MII_BMSR          1
#define MII_PHYID1        2
#define MII_PHYID2        3
#define MII_ANAR          4
#define MII_ANLPAR        5
#define MII_GBCR          9
#define MII_GBSR          10
#define MII_ESTATUS       15
#define BMCR_RESET        0x8000
#define BMCR_ANENABLE     0x1000
#define BMCR_ANRESTART    0x0200
#define BMSR_LINK         0x0004
#define BMSR_ANEGCOMPLETE 0x0020
#define BMSR_ESTATEN      0x0100
#define ANAR_CSMA         0x0001
#define ANAR_10FD         0x0040
#define ANAR_100FD        0x0100
#define GBCR_1000FD       0x0200
#define GBSR_LP_1000FD    0x0800
#define ESTATUS_1000T_FD  0x2000

#define ADV_10   0x1
#define ADV_100  0x2
#define ADV_1000 0x4

// The fixed address when the device tree gives none. Bit 1 of byte 0 marks
// it as locally administered.
static const UInt8 kFixedMac[6] = { 0x02, 0x48, 0x42, 0x00, 0x00, 0x01 };

// The hardware counters, in the order of fHwBase and fHwCount.
enum { HW_FCS, HW_MISSED, HW_OVERFLOW, HW_RUNT, HW_OVERSIZE, HW_COUNT };
static const UInt32 kHwCounter[HW_COUNT] = { HARBOR_ETH_RX_FCS_ERR, HARBOR_ETH_RX_MISSED,
    HARBOR_ETH_RX_OVERFLOW, HARBOR_ETH_RX_RUNT, HARBOR_ETH_RX_OVERSIZE };

static inline void
ioFence(void)
{
#if defined(__riscv)
    __asm__ volatile("fence iorw, iorw" ::: "memory");
#else
    __sync_synchronize();
#endif
}

static UInt32
readCell(IOService *provider, const char *key)
{
    OSData *data = OSDynamicCast(OSData, provider->getProperty(key));
    if (data == NULL || data->getLength() < sizeof(UInt32)) {
        return 0;
    }
    return *(const UInt32 *)data->getBytesNoCopy();
}

// Sleeps one poll step. Returns false when timeoutUs is used up.
static bool
pollStep(UInt32 *elapsedUs, UInt32 timeoutUs)
{
    if (*elapsedUs >= timeoutUs) {
        return false;
    }
    if (*elapsedUs < 1000) {
        IODelay(10);
        *elapsedUs += 10;
    } else {
        IOSleep(1);
        *elapsedUs += 1000;
    }
    return true;
}

// Bit index in MC_HASH: the CRC32 state of the address, bit 0 as bit 5 of
// the index, as the RX filter reads it.
static UInt32
hashIndex(const UInt8 *addr)
{
    UInt32 crc = 0xFFFFFFFF;
    for (int i = 0; i < 6; i++) {
        crc ^= addr[i];
        for (int b = 0; b < 8; b++) {
            crc = (crc >> 1) ^ ((crc & 1) != 0 ? 0xEDB88320 : 0);
        }
    }
    UInt32 index = 0;
    for (int i = 0; i < 6; i++) {
        index |= ((crc >> i) & 1) << (5 - i);
    }
    return index;
}

static inline UInt8 *
bufVirt(HarborEthPage *pages, UInt32 i)
{
    return pages[i / HARBOR_ETH_PER_PAGE].virt + (i % HARBOR_ETH_PER_PAGE) * HARBOR_ETH_BUF;
}

static inline UInt32
bufPhys(HarborEthPage *pages, UInt32 i)
{
    return pages[i / HARBOR_ETH_PER_PAGE].phys + (i % HARBOR_ETH_PER_PAGE) * HARBOR_ETH_BUF;
}

UInt32
HarborEthernet::readReg(UInt32 offset)
{
    return OSSwapLittleToHostInt32(*(volatile UInt32 *)(fRegs + offset));
}

void
HarborEthernet::writeReg(UInt32 offset, UInt32 value)
{
    *(volatile UInt32 *)(fRegs + offset) = OSSwapHostToLittleInt32(value);
}

bool
HarborEthernet::init(OSDictionary *properties)
{
    if (!IOEthernetController::init(properties)) {
        return false;
    }
    fProvider = NULL;
    fRegs = NULL;
    fCaps = 0;
    fInputHz = 0;
    fMaxMbps = 1000;
    fWorkLoop = NULL;
    fTimerAdded = false;
    fInterruptAdded = false;
    fUseInterrupt = false;
    fNetif = NULL;
    fNetStats = NULL;
    fEthStats = NULL;
    fTxLock = NULL;
    bzero(&fDescPage, sizeof(fDescPage));
    bzero(fTxPages, sizeof(fTxPages));
    bzero(fRxPages, sizeof(fRxPages));
    fTxDesc = NULL;
    fRxDesc = NULL;
    fTxGiven = 0;
    fTxDone = 0;
    fRxGiven = 0;
    fRxDone = 0;
    fTxLastDone = 0;
    fTxStuckMs = 0;
    bzero(&fMac, sizeof(fMac));
    fCtrl = 0;
    fRunning = false;
    fTxOpen = false;
    fEnabled = false;
    fPromisc = false;
    fMulticast = false;
    fMulticastAll = false;
    fHashLo = 0;
    fHashHi = 0;
    fPhy = 0;
    fPhyId = 0;
    fPhyHas1000 = false;
    fPhyGigabit = false;
    fAdvertise = 0;
    fLinkUp = false;
    fLinkCode = HARBOR_ETH_SPEED_1000;
    fLinkMs = 0;
    fNoCommonLogged = false;
    fSpeedFailLogged = false;
    fStopFailLogged = false;
    fRingLogged = false;
    fRestartsInTick = 0;
    bzero(fHwBase, sizeof(fHwBase));
    bzero(fHwCount, sizeof(fHwCount));
    fTxErrors = 0;
    fRxErrors = 0;
    fRxNoBuffers = 0;
    fRingRestarts = 0;
    fRingErrors = 0;
    fTxTimeouts = 0;
    fInterrupts = 0;
    fStallRecoveries = 0;
    fPublishedSum = ~0ULL;
    return true;
}

void
HarborEthernet::free(void)
{
    freeRings();
    fInterrupt.reset();
    fTimer.reset();
    fMap.reset();
    if (fWorkLoop != NULL) {
        fWorkLoop->release();
        fWorkLoop = NULL;
    }
    if (fTxLock != NULL) {
        IOSimpleLockFree(fTxLock);
        fTxLock = NULL;
    }
    IOEthernetController::free();
}

bool
HarborEthernet::createWorkLoop(void)
{
    fWorkLoop = IOWorkLoop::workLoop();
    return fWorkLoop != NULL;
}

IOWorkLoop *
HarborEthernet::getWorkLoop(void) const
{
    return fWorkLoop;
}

// The interface calls outputPacket() directly, from more than one thread.
// fTxLock serializes the TX ring.
IOOutputQueue *
HarborEthernet::createOutputQueue(void)
{
    return NULL;
}

bool
HarborEthernet::start(IOService *provider)
{
    if (!IOEthernetController::start(provider)) {
        return false;
    }
    fProvider = provider;

    fMap.reset(provider->mapDeviceMemoryWithIndex(0, kIOMapInhibitCache), OSNoRetain);
    if (!fMap || fMap->getLength() < HARBOR_ETH_REG_SIZE) {
        IOLog("HarborEthernet: %s has no register window\n", provider->getName());
        return startFailed(provider);
    }
    fRegs = (volatile UInt8 *)fMap->getVirtualAddress();

    UInt32 id = readReg(HARBOR_ETH_ID);
    if (id != HARBOR_ETH_ID_VALUE) {
        IOLog("HarborEthernet: %s ID reads 0x%08x, not a Harbor MAC\n", provider->getName(), id);
        fRegs = NULL;
        return startFailed(provider);
    }
    fCaps = readReg(HARBOR_ETH_HW_CAPS);
    if (HARBOR_ETH_CAPS_DESC(fCaps) != 4) {
        IOLog("HarborEthernet: descriptors of %u bytes, only 16 is supported\n",
            1U << HARBOR_ETH_CAPS_DESC(fCaps));
        return startFailed(provider);
    }

    fInputHz = readCell(provider, "clock-frequency");
    UInt32 maxSpeed = readCell(provider, "max-speed");
    fMaxMbps = maxSpeed == 0 ? 1000 : maxSpeed;
    if ((fCaps & HARBOR_ETH_CAPS_GIGABIT) == 0 && fMaxMbps > 100) {
        fMaxMbps = 100;
    }
    // MDC = clock / (2 * (MDIO_DIV + 1)), at most 2.5 MHz (IEEE 802.3 22.2.2.13).
    // With no clock-frequency, the reset value of 63 stays.
    if (fInputHz != 0) {
        UInt32 div = (fInputHz + 2 * MDC_HZ - 1) / (2 * MDC_HZ);
        div = div == 0 ? 0 : div - 1;
        writeReg(HARBOR_ETH_MDIO_DIV, div > 255 ? 255 : div);
    }

    fTxLock = IOSimpleLockAlloc();
    if (fTxLock == NULL) {
        IOLog("HarborEthernet: no memory for the TX lock\n");
        return startFailed(provider);
    }

    // Stop a ring that the firmware left running before the memory changes.
    writeReg(HARBOR_ETH_INT_ENABLE, 0);
    if (stopMac() != kIOReturnSuccess) {
        IOLog("HarborEthernet: the DMA does not stop, STATUS 0x%08x\n", readReg(HARBOR_ETH_STATUS));
        return startFailed(provider);
    }
    if (pollReg(HARBOR_ETH_STATUS, HARBOR_ETH_STATUS_PHY_RESET, 0, PHY_HOLD_US) != kIOReturnSuccess) {
        IOLog("HarborEthernet: the PHY stays in reset\n");
        return startFailed(provider);
    }
    if (!allocRings()) {
        IOLog("HarborEthernet: no DMA memory below 4 GB for the rings\n");
        return startFailed(provider);
    }

    readMacAddress();
    writeMacAddress();
    writeFilter();

    if (!findPhy()) {
        IOLog("HarborEthernet: no PHY answers on MDIO\n");
        return startFailed(provider);
    }
    IOReturn ret = initPhy();
    if (ret != kIOReturnSuccess) {
        IOLog("HarborEthernet: PHY %u init failed, 0x%08x\n", fPhy, ret);
        return startFailed(provider);
    }
    if (!publishMedia()) {
        IOLog("HarborEthernet: could not publish the media\n");
        return startFailed(provider);
    }
    for (int k = 0; k < HW_COUNT; k++) {
        fHwBase[k] = readReg(kHwCounter[k]);
    }

    fTimer.reset(IOTimerEventSource::timerEventSource(this, &HarborEthernet::timerFired), OSNoRetain);
    if (!fTimer || fWorkLoop->addEventSource(fTimer.get()) != kIOReturnSuccess) {
        IOLog("HarborEthernet: no timer\n");
        return startFailed(provider);
    }
    fTimerAdded = true;

    OSBoolean *useInterrupt = OSDynamicCast(OSBoolean, getProperty("HarborEthernetUseInterrupt"));
    if (useInterrupt != NULL && useInterrupt->isTrue()) {
        fUseInterrupt = setupInterrupt();
    }
    setProperty("HarborEthernetInterruptMode", fUseInterrupt ? "interrupt" : "polled");
    publishCounters();

    if (!attachInterface((IONetworkInterface **)&fNetif, true)) {
        IOLog("HarborEthernet: could not attach the interface\n");
        return startFailed(provider);
    }
    setLinkStatus(kIONetworkLinkValid, NULL);

    IOLog("HarborEthernet: %02x:%02x:%02x:%02x:%02x:%02x, PHY %u ID 0x%08x, up to %u Mbps, caps 0x%08x, %s\n",
        fMac.bytes[0], fMac.bytes[1], fMac.bytes[2], fMac.bytes[3], fMac.bytes[4], fMac.bytes[5], fPhy,
        fPhyId, fPhyGigabit ? 1000 : (fMaxMbps >= 100 ? 100 : 10), fCaps,
        fUseInterrupt ? "interrupt and poll" : "polled");
    return true;
}

// The fail paths of start() after IOEthernetController::start().
bool
HarborEthernet::startFailed(IOService *provider)
{
    teardown();
    IOEthernetController::stop(provider);
    return false;
}

void
HarborEthernet::stop(IOService *provider)
{
    if (fNetif != NULL) {
        detachInterface(fNetif, true);
        fNetif->release();
        fNetif = NULL;
    }
    teardown();
    IOEthernetController::stop(provider);
}

// After this, no timer, interrupt or output touches the registers.
void
HarborEthernet::teardown(void)
{
    if (fTxLock != NULL) {
        IOSimpleLockLock(fTxLock);
        fEnabled = false;
        fTxOpen = false;
        IOSimpleLockUnlock(fTxLock);
    }
    if (fTimerAdded) {
        fTimer->cancelTimeout();
        fWorkLoop->removeEventSource(fTimer.get());
        fTimerAdded = false;
    }
    if (fRegs != NULL) {
        writeReg(HARBOR_ETH_INT_ENABLE, 0);
        ioFence();
    }
    if (fInterruptAdded) {
        fInterrupt->disable();
        fWorkLoop->removeEventSource(fInterrupt.get());
        fInterruptAdded = false;
    }
    fUseInterrupt = false;
    bool stopped = true;
    if (fRegs != NULL) {
        stopped = stopMac() == kIOReturnSuccess;
        fRegs = NULL;
        ioFence();
    }
    // A DMA that did not stop can still write the buffers, so they stay.
    if (stopped) {
        freeRings();
    } else {
        IOLog("HarborEthernet: the DMA did not stop, its %u pages are not freed\n",
            1 + (HARBOR_ETH_TX_N + HARBOR_ETH_RX_N) / HARBOR_ETH_PER_PAGE);
        bzero(&fDescPage, sizeof(fDescPage));
        bzero(fTxPages, sizeof(fTxPages));
        bzero(fRxPages, sizeof(fRxPages));
    }
    fTxDesc = NULL;
    fRxDesc = NULL;
    fMap.reset();
}

bool
HarborEthernet::allocPage(HarborEthPage *page)
{
    IOBufferMemoryDescriptor *md = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(
        kernel_task, kIODirectionInOut | kIOMemoryPhysicallyContiguous, HARBOR_ETH_PAGE, DMA_MASK);
    if (md == NULL) {
        return false;
    }
    if (md->prepare() != kIOReturnSuccess) {
        md->release();
        return false;
    }
    IOByteCount length = 0;
    addr64_t phys = md->getPhysicalSegment(0, &length, kIOMemoryMapperNone);
    if (phys == 0 || length < HARBOR_ETH_PAGE || phys + HARBOR_ETH_PAGE > 0x100000000ULL) {
        md->complete();
        md->release();
        return false;
    }
    page->md = md;
    page->virt = (UInt8 *)md->getBytesNoCopy();
    page->phys = (UInt32)phys;
    bzero(page->virt, HARBOR_ETH_PAGE);
    return true;
}

void
HarborEthernet::freePage(HarborEthPage *page)
{
    if (page->md != NULL) {
        page->md->complete();
        page->md->release();
    }
    bzero(page, sizeof(*page));
}

// One page has both descriptor rings, TX at 0 and RX at 2 KB. Each other
// page has two 2 KB buffers.
bool
HarborEthernet::allocRings(void)
{
    if (!allocPage(&fDescPage)) {
        return false;
    }
    for (UInt32 i = 0; i < HARBOR_ETH_TX_N / HARBOR_ETH_PER_PAGE; i++) {
        if (!allocPage(&fTxPages[i])) {
            return false;
        }
    }
    for (UInt32 i = 0; i < HARBOR_ETH_RX_N / HARBOR_ETH_PER_PAGE; i++) {
        if (!allocPage(&fRxPages[i])) {
            return false;
        }
    }
    fTxDesc = (volatile UInt32 *)fDescPage.virt;
    fRxDesc = (volatile UInt32 *)(fDescPage.virt + HARBOR_ETH_PAGE / 2);
    return true;
}

void
HarborEthernet::freeRings(void)
{
    freePage(&fDescPage);
    for (UInt32 i = 0; i < HARBOR_ETH_TX_N / HARBOR_ETH_PER_PAGE; i++) {
        freePage(&fTxPages[i]);
    }
    for (UInt32 i = 0; i < HARBOR_ETH_RX_N / HARBOR_ETH_PER_PAGE; i++) {
        freePage(&fRxPages[i]);
    }
}

// DT local-mac-address, else mac-address, else kFixedMac.
void
HarborEthernet::readMacAddress(void)
{
    static const char *keys[] = { "local-mac-address", "mac-address" };
    for (unsigned k = 0; k < sizeof(keys) / sizeof(keys[0]); k++) {
        OSData *data = OSDynamicCast(OSData, fProvider->getProperty(keys[k]));
        if (data == NULL || data->getLength() != 6) {
            continue;
        }
        const UInt8 *b = (const UInt8 *)data->getBytesNoCopy();
        bool zero = (b[0] | b[1] | b[2] | b[3] | b[4] | b[5]) == 0;
        if (!zero && (b[0] & 1) == 0) {
            bcopy(b, fMac.bytes, 6);
            return;
        }
    }
    bcopy(kFixedMac, fMac.bytes, 6);
}

// MAC_LO and MAC_HI hold address byte i in bits [8i+7:8i]. The RX MAC reads
// them bit by bit, so RX must be stopped.
void
HarborEthernet::writeMacAddress(void)
{
    const UInt8 *b = fMac.bytes;
    writeReg(HARBOR_ETH_MAC_LO, b[0] | ((UInt32)b[1] << 8) | ((UInt32)b[2] << 16) | ((UInt32)b[3] << 24));
    writeReg(HARBOR_ETH_MAC_HI, b[4] | ((UInt32)b[5] << 8));
}

void
HarborEthernet::writeCtrl(void)
{
    writeReg(HARBOR_ETH_CTRL, fCtrl | (fRunning ? HARBOR_ETH_CTRL_TX_EN | HARBOR_ETH_CTRL_RX_EN : 0));
}

// MC_HASH and promisc can change while frames flow.
void
HarborEthernet::writeFilter(void)
{
    bool hash = (fCaps & HARBOR_ETH_CAPS_MC_HASH) != 0;
    bool promisc = fPromisc || ((fMulticast || fMulticastAll) && !hash);
    if (hash) {
        writeReg(HARBOR_ETH_MC_HASH_LO, fMulticastAll ? 0xFFFFFFFF : (fMulticast ? fHashLo : 0));
        writeReg(HARBOR_ETH_MC_HASH_HI, fMulticastAll ? 0xFFFFFFFF : (fMulticast ? fHashHi : 0));
    }
    fCtrl &= ~HARBOR_ETH_CTRL_PROMISC;
    if (promisc && (fCaps & HARBOR_ETH_CAPS_PROMISC) != 0) {
        fCtrl |= HARBOR_ETH_CTRL_PROMISC;
    }
    writeCtrl();
}

bool
HarborEthernet::setupInterrupt(void)
{
    if (fProvider->getProperty(gIOInterruptSpecifiersKey) == NULL) {
        IOLog("HarborEthernet: %s has no interrupt, polled\n", fProvider->getName());
        return false;
    }
    fInterrupt.reset(
        IOFilterInterruptEventSource::filterInterruptEventSource(this,
            OSMemberFunctionCast(IOInterruptEventSource::Action, this, &HarborEthernet::interruptOccurred),
            OSMemberFunctionCast(
                IOFilterInterruptEventSource::Filter, this, &HarborEthernet::interruptFilter),
            fProvider, 0),
        OSNoRetain);
    if (!fInterrupt) {
        IOLog("HarborEthernet: could not register the interrupt of %s, polled\n", fProvider->getName());
        return false;
    }
    if (fWorkLoop->addEventSource(fInterrupt.get()) != kIOReturnSuccess) {
        IOLog("HarborEthernet: could not add the interrupt to the work loop, polled\n");
        fInterrupt.reset();
        return false;
    }
    fInterruptAdded = true;
    writeReg(HARBOR_ETH_INT_ENABLE, 0);
    fInterrupt->enable();
    return true;
}

// Runs at interrupt level, before the PLIC complete. The line is high while
// a bit is set in both INT_STATUS and INT_ENABLE, so a clear of INT_ENABLE
// lowers it.
bool
HarborEthernet::interruptFilter(IOFilterInterruptEventSource *sender)
{
    (void)sender;

    volatile UInt8 *regs = fRegs;
    if (regs == NULL) {
        return false;
    }
    UInt32 enable = OSSwapLittleToHostInt32(*(volatile UInt32 *)(regs + HARBOR_ETH_INT_ENABLE));
    UInt32 status = OSSwapLittleToHostInt32(*(volatile UInt32 *)(regs + HARBOR_ETH_INT_STATUS));
    if (status == 0xFFFFFFFF || (status & enable) == 0) {
        return false;
    }
    *(volatile UInt32 *)(regs + HARBOR_ETH_INT_ENABLE) = 0;
    // The read comes back after the store is done, so the line is low before
    // the complete opens the PLIC gateway again.
    ioFence();
    (void)*(volatile UInt32 *)(regs + HARBOR_ETH_INT_ENABLE);
    ioFence();
    return true;
}

// The events that come during service() set INT_STATUS again, and the
// INT_ENABLE write at the end raises the line for them.
void
HarborEthernet::interruptOccurred(IOInterruptEventSource *sender, int count)
{
    (void)sender;
    (void)count;

    fInterrupts++;
    if (!fEnabled || fRegs == NULL) {
        return;
    }
    writeReg(HARBOR_ETH_INT_STATUS, readReg(HARBOR_ETH_INT_STATUS));
    // The clear must be done before the descriptor reads, or it can clear an
    // event that comes after them.
    ioFence();
    service();
    if (fUseInterrupt) {
        writeReg(HARBOR_ETH_INT_ENABLE, IRQ_MASK);
    }
}

void
HarborEthernet::timerFired(OSObject *owner, IOTimerEventSource *sender)
{
    HarborEthernet *self = OSDynamicCast(HarborEthernet, owner);
    if (self == NULL || !self->fEnabled) {
        return;
    }
    UInt32 pollMs = self->fUseInterrupt ? IRQ_POLL_MS : POLL_MS;
    self->service();
    self->fLinkMs += pollMs;
    if (self->fLinkMs >= LINK_MS) {
        self->fLinkMs = 0;
        self->slowTick();
    }
    if (self->fEnabled) {
        sender->setTimeoutMS(pollMs);
    }
}

// Once a second: link, the TX watchdog and the counters. A ring that did not
// restart gets one more try while the link is up.
void
HarborEthernet::slowTick(void)
{
    fRestartsInTick = 0;
    fRingLogged = false;
    pollLink();

    UInt32 status = readReg(HARBOR_ETH_STATUS);
    if (!fTxOpen) {
        if (fLinkUp) {
            restartRings("the last restart did not stop the DMA");
        }
    } else {
        UInt32 given = fTxGiven;
        UInt32 done = fTxDone;
        if (given != done && done == fTxLastDone && fLinkUp) {
            fTxStuckMs += LINK_MS;
        } else {
            fTxStuckMs = 0;
        }
        fTxLastDone = done;
        if (fTxStuckMs >= TX_STUCK_MS) {
            fTxTimeouts++;
            IOLog("HarborEthernet: TX head %u stays at index %u, STATUS 0x%08x\n",
                readReg(HARBOR_ETH_TX_HEAD), done % HARBOR_ETH_TX_N, status);
            restartRings("TX timeout");
        }
    }

    readHwCounters();
    publishCounters();
}

IOReturn
HarborEthernet::pollReg(UInt32 offset, UInt32 mask, UInt32 value, UInt32 timeoutUs)
{
    for (UInt32 elapsed = 0;;) {
        if ((readReg(offset) & mask) == value) {
            return kIOReturnSuccess;
        }
        if (!pollStep(&elapsed, timeoutUs)) {
            return kIOReturnTimeout;
        }
    }
}

IOReturn
HarborEthernet::mdioRead(UInt32 reg, UInt32 *value)
{
    IOReturn ret = pollReg(HARBOR_ETH_MDIO_CTRL, HARBOR_ETH_MDIO_BUSY, 0, MDIO_US);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    writeReg(HARBOR_ETH_MDIO_CTRL, reg | (fPhy << HARBOR_ETH_MDIO_PHY_SHIFT) | HARBOR_ETH_MDIO_START);
    ioFence();
    ret = pollReg(HARBOR_ETH_MDIO_CTRL, HARBOR_ETH_MDIO_BUSY, 0, MDIO_US);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    *value = readReg(HARBOR_ETH_MDIO_DATA) & 0xFFFF;
    return kIOReturnSuccess;
}

IOReturn
HarborEthernet::mdioWrite(UInt32 reg, UInt32 value)
{
    IOReturn ret = pollReg(HARBOR_ETH_MDIO_CTRL, HARBOR_ETH_MDIO_BUSY, 0, MDIO_US);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    writeReg(HARBOR_ETH_MDIO_DATA, value & 0xFFFF);
    ioFence();
    writeReg(HARBOR_ETH_MDIO_CTRL,
        reg | (fPhy << HARBOR_ETH_MDIO_PHY_SHIFT) | HARBOR_ETH_MDIO_WRITE | HARBOR_ETH_MDIO_START);
    ioFence();
    return pollReg(HARBOR_ETH_MDIO_CTRL, HARBOR_ETH_MDIO_BUSY, 0, MDIO_US);
}

// The PHY address comes from mdio/ethernet-phy@N reg in the device tree.
// Without it, the first address with a PHY ID is used.
bool
HarborEthernet::findPhy(void)
{
    UInt32 id1 = 0;
    UInt32 id2 = 0;
    bool found = false;

    OSIterator *mdios = fProvider->getChildIterator(gIODTPlane);
    if (mdios != NULL) {
        while (!found) {
            IORegistryEntry *mdio = OSDynamicCast(IORegistryEntry, mdios->getNextObject());
            if (mdio == NULL) {
                break;
            }
            if (strcmp(mdio->getName(gIODTPlane), "mdio") != 0) {
                continue;
            }
            OSIterator *phys = mdio->getChildIterator(gIODTPlane);
            if (phys == NULL) {
                continue;
            }
            IORegistryEntry *phy;
            while (!found && (phy = OSDynamicCast(IORegistryEntry, phys->getNextObject())) != NULL) {
                OSData *reg = OSDynamicCast(OSData, phy->getProperty("reg"));
                if (reg != NULL && reg->getLength() >= sizeof(UInt32)) {
                    fPhy = *(const UInt32 *)reg->getBytesNoCopy() & 31;
                    found = true;
                }
            }
            phys->release();
        }
        mdios->release();
    }
    if (found && mdioRead(MII_PHYID1, &id1) == kIOReturnSuccess && id1 != 0 && id1 != 0xFFFF) {
        mdioRead(MII_PHYID2, &id2);
        fPhyId = (id1 << 16) | id2;
        return true;
    }
    if (found) {
        IOLog("HarborEthernet: no PHY ID at the device tree address %u, scanning\n", fPhy);
    }
    for (fPhy = 0; fPhy < 32; fPhy++) {
        if (mdioRead(MII_PHYID1, &id1) == kIOReturnSuccess && id1 != 0 && id1 != 0xFFFF) {
            mdioRead(MII_PHYID2, &id2);
            fPhyId = (id1 << 16) | id2;
            return true;
        }
    }
    fPhy = 0;
    return false;
}

IOReturn
HarborEthernet::initPhy(void)
{
    IOReturn ret = mdioWrite(MII_BMCR, BMCR_RESET);
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    UInt32 bmcr = BMCR_RESET;
    for (UInt32 elapsed = 0; (bmcr & BMCR_RESET) != 0;) {
        ret = mdioRead(MII_BMCR, &bmcr);
        if (ret != kIOReturnSuccess) {
            return ret;
        }
        if ((bmcr & BMCR_RESET) != 0 && !pollStep(&elapsed, PHY_RESET_US)) {
            return kIOReturnTimeout;
        }
    }

    UInt32 bmsr = 0;
    UInt32 estatus = 0;
    ret = mdioRead(MII_BMSR, &bmsr);
    if (ret == kIOReturnSuccess && (bmsr & BMSR_ESTATEN) != 0) {
        ret = mdioRead(MII_ESTATUS, &estatus);
    }
    if (ret != kIOReturnSuccess) {
        return ret;
    }
    fPhyHas1000 = (estatus & ESTATUS_1000T_FD) != 0;
    fPhyGigabit = fPhyHas1000 && fMaxMbps >= 1000;
    fAdvertise = ADV_10 | (fMaxMbps >= 100 ? ADV_100 : 0) | (fPhyGigabit ? ADV_1000 : 0);
    return restartAutoneg();
}

// The MAC has no half duplex, so only the full duplex modes are advertised.
// The MAC sends and takes no pause frames, so pause is not advertised. A
// gigabit PHY gets GBCR 0 when the MAC or the device tree does not allow
// 1000 Mbps, because its reset value can advertise it.
IOReturn
HarborEthernet::restartAutoneg(void)
{
    UInt32 anar = ANAR_CSMA | ((fAdvertise & ADV_10) != 0 ? ANAR_10FD : 0)
        | ((fAdvertise & ADV_100) != 0 ? ANAR_100FD : 0);
    IOReturn ret = mdioWrite(MII_ANAR, anar);
    if (ret == kIOReturnSuccess && fPhyHas1000) {
        ret = mdioWrite(MII_GBCR, (fAdvertise & ADV_1000) != 0 ? GBCR_1000FD : 0);
    }
    if (ret == kIOReturnSuccess) {
        ret = mdioWrite(MII_BMCR, BMCR_ANENABLE | BMCR_ANRESTART);
    }
    return ret;
}

bool
HarborEthernet::publishMedia(void)
{
    struct {
        IOMediumType type;
        UInt64 speed;
        bool on;
    } media[] = {
        { kIOMediumEthernetAuto, 0, true },
        { kIOMediumEthernet10BaseT | kIOMediumOptionFullDuplex, 10000000ULL, true },
        { kIOMediumEthernet100BaseTX | kIOMediumOptionFullDuplex, 100000000ULL, fMaxMbps >= 100 },
        { kIOMediumEthernet1000BaseT | kIOMediumOptionFullDuplex, 1000000000ULL, fPhyGigabit },
    };
    OSDictionary *dict = OSDictionary::withCapacity(4);
    if (dict == NULL) {
        return false;
    }
    bool ok = true;
    for (unsigned i = 0; i < sizeof(media) / sizeof(media[0]) && ok; i++) {
        if (!media[i].on) {
            continue;
        }
        IONetworkMedium *medium = IONetworkMedium::medium(media[i].type, media[i].speed);
        ok = medium != NULL && IONetworkMedium::addMedium(dict, medium);
        OSSafeReleaseNULL(medium);
    }
    ok = ok && publishMediumDictionary(dict);
    dict->release();
    if (ok) {
        ok = setCurrentMedium(
            IONetworkMedium::getMediumWithType(getMediumDictionary(), kIOMediumEthernetAuto));
    }
    return ok;
}

// A fixed medium is autonegotiation with only that mode advertised.
IOReturn
HarborEthernet::selectMedium(const IONetworkMedium *medium)
{
    if (medium == NULL || fRegs == NULL) {
        return kIOReturnBadArgument;
    }
    UInt32 sub = IOMediumGetSubType(medium->getType());
    UInt32 adv;
    if (sub == IOMediumGetSubType(kIOMediumEthernetAuto)) {
        adv = ADV_10 | (fMaxMbps >= 100 ? ADV_100 : 0) | (fPhyGigabit ? ADV_1000 : 0);
    } else if (sub == IOMediumGetSubType(kIOMediumEthernet10BaseT)) {
        adv = ADV_10;
    } else if (sub == IOMediumGetSubType(kIOMediumEthernet100BaseTX) && fMaxMbps >= 100) {
        adv = ADV_100;
    } else if (sub == IOMediumGetSubType(kIOMediumEthernet1000BaseT) && fPhyGigabit) {
        adv = ADV_1000;
    } else {
        return kIOReturnUnsupported;
    }
    fAdvertise = adv;
    IOReturn ret = restartAutoneg();
    if (ret == kIOReturnSuccess) {
        setCurrentMedium(medium);
    }
    return ret;
}

// IEEE 802.3 annex 28B.3 priority, full duplex modes only.
void
HarborEthernet::pollLink(void)
{
    UInt32 bmsr = 0;
    // BMSR link status latches low, so the second read gives the state now.
    if (mdioRead(MII_BMSR, &bmsr) != kIOReturnSuccess || mdioRead(MII_BMSR, &bmsr) != kIOReturnSuccess) {
        return;
    }
    bool up = (bmsr & BMSR_LINK) != 0 && (bmsr & BMSR_ANEGCOMPLETE) != 0;
    UInt32 code = fLinkCode;
    if (up) {
        UInt32 anar = 0;
        UInt32 anlpar = 0;
        UInt32 gbcr = 0;
        UInt32 gbsr = 0;
        if (mdioRead(MII_ANAR, &anar) != kIOReturnSuccess
            || mdioRead(MII_ANLPAR, &anlpar) != kIOReturnSuccess) {
            return;
        }
        if (fPhyHas1000
            && (mdioRead(MII_GBCR, &gbcr) != kIOReturnSuccess
                || mdioRead(MII_GBSR, &gbsr) != kIOReturnSuccess)) {
            return;
        }
        if ((gbcr & GBCR_1000FD) != 0 && (gbsr & GBSR_LP_1000FD) != 0) {
            code = HARBOR_ETH_SPEED_1000;
        } else if ((anar & anlpar & ANAR_100FD) != 0) {
            code = HARBOR_ETH_SPEED_100;
        } else if ((anar & anlpar & ANAR_10FD) != 0) {
            code = HARBOR_ETH_SPEED_10;
        } else {
            if (!fNoCommonLogged) {
                IOLog("HarborEthernet: the link partner has no full duplex mode in common, ANLPAR 0x%04x\n",
                    anlpar);
                fNoCommonLogged = true;
            }
            up = false;
        }
    }
    if (!up) {
        if (fLinkUp) {
            fLinkUp = false;
            setLinkStatus(kIONetworkLinkValid, NULL);
            IOLog("HarborEthernet: link down\n");
        }
        // At 1000 Mbps a GMII MAC sends on its own 125 MHz clock, so TX does
        // not stall when the PHY stops TX_CLK with no link.
        if ((fCaps & HARBOR_ETH_CAPS_GMII) != 0) {
            setSpeed(HARBOR_ETH_SPEED_1000);
        }
        return;
    }
    fNoCommonLogged = false;

    // setSpeed() reads STATUS and returns at once when the MAC already uses
    // the speed. Until the speed is applied the link reads down, and the
    // next poll tries again.
    if (setSpeed(code) != kIOReturnSuccess) {
        if (!fSpeedFailLogged) {
            IOLog("HarborEthernet: TX does not take speed code %u, STATUS 0x%08x\n", code,
                readReg(HARBOR_ETH_STATUS));
            fSpeedFailLogged = true;
        }
        if (fLinkUp) {
            fLinkUp = false;
            setLinkStatus(kIONetworkLinkValid, NULL);
        }
        return;
    }
    fSpeedFailLogged = false;
    if (fLinkUp && code == fLinkCode) {
        return;
    }
    fLinkUp = true;
    fLinkCode = code;
    static const IOMediumType types[]
        = { kIOMediumEthernet10BaseT, kIOMediumEthernet100BaseTX, kIOMediumEthernet1000BaseT };
    static const UInt32 mbps[] = { 10, 100, 1000 };
    const IONetworkMedium *medium
        = IONetworkMedium::getMediumWithType(getMediumDictionary(), types[code] | kIOMediumOptionFullDuplex);
    setLinkStatus(kIONetworkLinkValid | kIONetworkLinkActive, medium, (UInt64)mbps[code] * 1000000ULL);
    IOLog("HarborEthernet: link up, %u Mbps full duplex\n", mbps[code]);
}

// A GMII MAC applies a new CTRL speed only while TX and RX are stopped, or
// their PHY clock is lost, or TX stalls for its PHY clock. STATUS [9:8]
// then shows the speed in use.
IOReturn
HarborEthernet::setSpeed(UInt32 code)
{
    bool gmii = (fCaps & HARBOR_ETH_CAPS_GMII) != 0;
    UInt32 want = (fCtrl & ~HARBOR_ETH_CTRL_SPEED_MASK) | (code << HARBOR_ETH_CTRL_SPEED_SHIFT);
    if (want == fCtrl && (!gmii || HARBOR_ETH_STATUS_TX_SPEED(readReg(HARBOR_ETH_STATUS)) == code)) {
        return kIOReturnSuccess;
    }
    bool running = fRunning;
    fRunning = false;
    writeCtrl();
    IOReturn ret = kIOReturnTimeout;
    for (UInt32 elapsed = 0;;) {
        UInt32 s = readReg(HARBOR_ETH_STATUS);
        if (txStopped(s) && rxStopped(s)) {
            ret = kIOReturnSuccess;
            break;
        }
        if (!pollStep(&elapsed, STOP_US)) {
            break;
        }
    }
    fCtrl = want;
    writeCtrl();
    if (ret == kIOReturnSuccess && gmii) {
        ret = pollReg(HARBOR_ETH_STATUS, 0x300, code << 8, STOP_US);
    }
    fRunning = running;
    writeCtrl();
    return ret;
}

// While a PHY clock is lost, the running bit of that side keeps its last
// value, so the clk_lost bit counts as stopped. A TX stall also counts.
bool
HarborEthernet::txStopped(UInt32 status)
{
    return (status & HARBOR_ETH_STATUS_TX_RUNNING) == 0
        || (status & (HARBOR_ETH_STATUS_TX_CLK_LOST | HARBOR_ETH_STATUS_TX_STALL)) != 0;
}

bool
HarborEthernet::rxStopped(UInt32 status)
{
    return (status & HARBOR_ETH_STATUS_RX_RUNNING) == 0 || (status & HARBOR_ETH_STATUS_RX_CLK_LOST) != 0;
}

// soft_reset waits until both DMAs are idle, then resets the FIFOs and the
// DMAs and clears TX_TAIL, RX_TAIL, INT_STATUS and the ring errors.
//
// A GMII MAC at 10 or 100 Mbps whose PHY stopped TX_CLK cannot end its frame,
// so the TX DMA stays busy. Then the speed 1000 write with tx_en and rx_en low
// ends the frame (eth_regs.dart tx_stall). fCtrl keeps the old speed, and
// setSpeed() sees from STATUS that the MAC uses another one.
IOReturn
HarborEthernet::stopMac(void)
{
    bool gmii = (fCaps & HARBOR_ETH_CAPS_GMII) != 0;
    bool forced = false;
    fRunning = false;
    writeReg(HARBOR_ETH_CTRL, fCtrl | HARBOR_ETH_CTRL_SOFT_RESET);
    ioFence();
    for (UInt32 elapsed = 0;;) {
        if ((readReg(HARBOR_ETH_CTRL) & HARBOR_ETH_CTRL_SOFT_RESET) == 0) {
            return kIOReturnSuccess;
        }
        if (gmii && !forced) {
            UInt32 s = readReg(HARBOR_ETH_STATUS);
            if ((s & HARBOR_ETH_STATUS_TX_STALL) != 0
                || (elapsed >= STOP_US && (s & HARBOR_ETH_STATUS_TX_RUNNING) != 0)) {
                forced = true;
                fStallRecoveries++;
                writeReg(HARBOR_ETH_CTRL,
                    (fCtrl & ~HARBOR_ETH_CTRL_SPEED_MASK)
                        | (HARBOR_ETH_SPEED_1000 << HARBOR_ETH_CTRL_SPEED_SHIFT)
                        | HARBOR_ETH_CTRL_SOFT_RESET);
                ioFence();
            }
        }
        if (!pollStep(&elapsed, 2 * STOP_US)) {
            return kIOReturnTimeout;
        }
    }
}

static inline void
armRx(volatile UInt32 *d, UInt32 phys)
{
    d[0] = OSSwapHostToLittleInt32(phys);
    d[1] = 0;
    d[3] = 0;
    d[2] = OSSwapHostToLittleInt32(HARBOR_ETH_BUF | HARBOR_ETH_DESC_OWN);
}

// Call with the MAC stopped. A ring of N entries holds N - 1 descriptors,
// as HEAD equal to TAIL means empty.
void
HarborEthernet::startRings(void)
{
    IOSimpleLockLock(fTxLock);
    fTxGiven = 0;
    fTxDone = 0;
    fTxLastDone = 0;
    fTxStuckMs = 0;
    bzero((void *)fTxDesc, HARBOR_ETH_TX_N * 16);
    IOSimpleLockUnlock(fTxLock);

    bzero((void *)fRxDesc, HARBOR_ETH_RX_N * 16);
    for (UInt32 i = 0; i < HARBOR_ETH_RX_N - 1; i++) {
        armRx(&fRxDesc[4 * i], bufPhys(fRxPages, i));
    }
    fRxDone = 0;
    fRxGiven = HARBOR_ETH_RX_N - 1;

    // A ring LO, HI or SIZE write sets its TAIL to 0, so TAIL comes after.
    writeReg(HARBOR_ETH_TX_RING_LO, fDescPage.phys);
    writeReg(HARBOR_ETH_TX_RING_HI, 0);
    writeReg(HARBOR_ETH_TX_RING_SIZE, HARBOR_ETH_TX_LOG);
    writeReg(HARBOR_ETH_RX_RING_LO, fDescPage.phys + HARBOR_ETH_PAGE / 2);
    writeReg(HARBOR_ETH_RX_RING_HI, 0);
    writeReg(HARBOR_ETH_RX_RING_SIZE, HARBOR_ETH_RX_LOG);
    ioFence();
    writeReg(HARBOR_ETH_RX_TAIL, fRxGiven % HARBOR_ETH_RX_N);
    writeReg(HARBOR_ETH_TX_TAIL, 0);
    writeReg(HARBOR_ETH_INT_STATUS, HARBOR_ETH_INT_ALL);
    writeReg(HARBOR_ETH_INT_ENABLE, fUseInterrupt ? IRQ_MASK : 0);
    fRunning = true;
    writeCtrl();

    IOSimpleLockLock(fTxLock);
    fTxOpen = true;
    IOSimpleLockUnlock(fTxLock);
}

// Frames in the TX ring are lost.
void
HarborEthernet::restartRings(const char *why)
{
    IOSimpleLockLock(fTxLock);
    fTxOpen = false;
    UInt32 lost = fTxGiven - fTxDone;
    fTxDone = fTxGiven;
    if (fNetStats != NULL) {
        fNetStats->outputErrors += lost;
    }
    IOSimpleLockUnlock(fTxLock);
    fRingRestarts++;
    fRestartsInTick++;
    bool log = !fRingLogged;
    fRingLogged = true;
    if (stopMac() != kIOReturnSuccess) {
        if (!fStopFailLogged) {
            IOLog(
                "HarborEthernet: %s, the DMA does not stop, STATUS 0x%08x, more tries while the link is up\n",
                why, readReg(HARBOR_ETH_STATUS));
            fStopFailLogged = true;
        }
        return;
    }
    if (log) {
        IOLog("HarborEthernet: %s, rings restarted, %u TX frames lost, %llu restarts\n", why, lost,
            fRingRestarts);
    }
    fStopFailLogged = false;
    startRings();
}

// Word 3 comes first, then OWN clears in word 2, so word 3 is valid once
// OWN reads 0.
void
HarborEthernet::reclaimTxLocked(void)
{
    while (fTxDone != fTxGiven) {
        volatile UInt32 *d = &fTxDesc[4 * (fTxDone % HARBOR_ETH_TX_N)];
        if ((OSSwapLittleToHostInt32(d[2]) & HARBOR_ETH_DESC_OWN) != 0) {
            break;
        }
        ioFence();
        UInt32 w3 = OSSwapLittleToHostInt32(d[3]);
        if ((w3 & HARBOR_ETH_TX_DONE) == 0 || HARBOR_ETH_TX_CODE(w3) != 0) {
            fTxErrors++;
            if (fNetStats != NULL) {
                fNetStats->outputErrors++;
            }
        } else if (fNetStats != NULL) {
            fNetStats->outputPackets++;
        }
        fTxDone++;
    }
}

UInt32
HarborEthernet::outputPacket(mbuf_t m, void *param)
{
    (void)param;

    size_t len = mbuf_pkthdr_len(m);
    if (len < MIN_FRAME || len > MAX_FRAME) {
        freePacket(m);
        return kIOReturnOutputDropped;
    }

    IOSimpleLockLock(fTxLock);
    if (!fTxOpen) {
        IOSimpleLockUnlock(fTxLock);
        freePacket(m);
        return kIOReturnOutputDropped;
    }
    reclaimTxLocked();
    if (fTxGiven - fTxDone >= HARBOR_ETH_TX_N - 1) {
        IOSimpleLockUnlock(fTxLock);
        return kIOReturnOutputStall;
    }
    UInt32 i = fTxGiven % HARBOR_ETH_TX_N;
    mbuf_copydata(m, 0, len, bufVirt(fTxPages, i));
    volatile UInt32 *d = &fTxDesc[4 * i];
    d[0] = OSSwapHostToLittleInt32(bufPhys(fTxPages, i));
    d[1] = 0;
    d[3] = 0;
    d[2] = OSSwapHostToLittleInt32((UInt32)len | HARBOR_ETH_DESC_SOP | HARBOR_ETH_DESC_EOP
        | HARBOR_ETH_DESC_OWN | (fUseInterrupt ? HARBOR_ETH_DESC_IRQ : 0));
    fTxGiven++;
    // The D-cache writes through, so after the fence the DMA reads the frame
    // and the descriptor from memory.
    ioFence();
    writeReg(HARBOR_ETH_TX_TAIL, fTxGiven % HARBOR_ETH_TX_N);
    IOSimpleLockUnlock(fTxLock);

    freePacket(m);
    return kIOReturnOutputSuccess;
}

void
HarborEthernet::dropRx(bool resource)
{
    if (resource) {
        fRxNoBuffers++;
        if (fEthStats != NULL) {
            fEthStats->dot3RxExtraEntry.resourceErrors++;
        }
    } else {
        fRxErrors++;
    }
    if (fNetStats != NULL) {
        fNetStats->inputErrors++;
    }
}

// The RX DMA drops bad frames itself while keep_bad is 0, and the counters
// count them. A word 3 error is a frame longer than the buffer.
void
HarborEthernet::serviceRx(void)
{
    UInt32 delivered = 0;
    UInt32 rearmed = 0;
    while (fRxDone != fRxGiven && rearmed < HARBOR_ETH_RX_N) {
        UInt32 i = fRxDone % HARBOR_ETH_RX_N;
        volatile UInt32 *d = &fRxDesc[4 * i];
        if ((OSSwapLittleToHostInt32(d[2]) & HARBOR_ETH_DESC_OWN) != 0) {
            break;
        }
        ioFence();
        UInt32 w3 = OSSwapLittleToHostInt32(d[3]);
        UInt32 len = HARBOR_ETH_RX_LENGTH(w3);
        if (HARBOR_ETH_RX_CODE(w3) != 0 || len < MIN_FRAME || len > HARBOR_ETH_BUF) {
            dropRx(false);
        } else {
            mbuf_t m = allocatePacket(len);
            if (m == NULL) {
                dropRx(true);
            } else if (mbuf_copyback(m, 0, len, bufVirt(fRxPages, i), MBUF_DONTWAIT) != 0) {
                freePacket(m);
                dropRx(true);
            } else {
                mbuf_pkthdr_setlen(m, len);
                mbuf_setlen(m, len);
                fNetif->inputPacket(m, len, IONetworkInterface::kInputOptionQueuePacket);
                if (fNetStats != NULL) {
                    fNetStats->inputPackets++;
                }
                delivered++;
            }
        }
        fRxDone++;
        // The descriptor at TAIL takes the next buffer. Its own buffer was
        // copied out one pass before.
        UInt32 j = fRxGiven % HARBOR_ETH_RX_N;
        armRx(&fRxDesc[4 * j], bufPhys(fRxPages, j));
        fRxGiven++;
        rearmed++;
    }
    if (rearmed != 0) {
        ioFence();
        writeReg(HARBOR_ETH_RX_TAIL, fRxGiven % HARBOR_ETH_RX_N);
    }
    if (delivered != 0) {
        fNetif->flushInputQueue();
    }
}

void
HarborEthernet::service(void)
{
    if (!fTxOpen || fNetif == NULL) {
        return;
    }
    // A ring error stops that ring until the ring reset. After RESTART_LIMIT
    // restarts in one slow tick, the stopped ring waits for the next tick, so
    // a bus error on each frame does not fill the log.
    UInt32 status = readReg(HARBOR_ETH_STATUS);
    if ((status & (HARBOR_ETH_STATUS_TX_RING_ERR | HARBOR_ETH_STATUS_RX_RING_ERR)) != 0) {
        if (fRestartsInTick >= RESTART_LIMIT) {
            return;
        }
        fRingErrors++;
        if (!fRingLogged) {
            IOLog("HarborEthernet: ring error, STATUS 0x%08x, %llu ring errors\n", status, fRingErrors);
        }
        restartRings("ring error");
        return;
    }
    IOSimpleLockLock(fTxLock);
    reclaimTxLocked();
    IOSimpleLockUnlock(fTxLock);
    serviceRx();
}

// The counters count at the MACs and wrap at 32 bits.
void
HarborEthernet::readHwCounters(void)
{
    UInt32 delta[HW_COUNT];
    UInt32 sum = 0;
    for (int k = 0; k < HW_COUNT; k++) {
        UInt32 v = readReg(kHwCounter[k]);
        delta[k] = v - fHwBase[k];
        fHwBase[k] = v;
        fHwCount[k] += delta[k];
        sum += delta[k];
    }
    if (fEthStats != NULL) {
        fEthStats->dot3StatsEntry.fcsErrors += delta[HW_FCS];
        fEthStats->dot3StatsEntry.missedFrames += delta[HW_MISSED];
        fEthStats->dot3StatsEntry.frameTooLongs += delta[HW_OVERSIZE];
        fEthStats->dot3RxExtraEntry.overruns += delta[HW_OVERFLOW];
        fEthStats->dot3RxExtraEntry.frameTooShorts += delta[HW_RUNT];
    }
    if (fNetStats != NULL) {
        fNetStats->inputErrors += sum;
    }
}

void
HarborEthernet::publishCounters(void)
{
    UInt64 sum = fHwCount[HW_FCS] + fHwCount[HW_MISSED] + fHwCount[HW_OVERFLOW] + fHwCount[HW_RUNT]
        + fHwCount[HW_OVERSIZE] + fTxErrors + fRxErrors + fRxNoBuffers + fRingRestarts + fRingErrors
        + fTxTimeouts + fInterrupts + fStallRecoveries;
    if (sum == fPublishedSum) {
        return;
    }
    fPublishedSum = sum;
    setProperty("RxFCSErrors", fHwCount[HW_FCS], 64);
    setProperty("RxMissed", fHwCount[HW_MISSED], 64);
    setProperty("RxOverflows", fHwCount[HW_OVERFLOW], 64);
    setProperty("RxRunts", fHwCount[HW_RUNT], 64);
    setProperty("RxOversize", fHwCount[HW_OVERSIZE], 64);
    setProperty("RxErrors", fRxErrors, 64);
    setProperty("RxNoBuffers", fRxNoBuffers, 64);
    setProperty("TxErrors", fTxErrors, 64);
    setProperty("TxTimeouts", fTxTimeouts, 64);
    setProperty("RingRestarts", fRingRestarts, 64);
    setProperty("RingErrors", fRingErrors, 64);
    setProperty("Interrupts", fInterrupts, 64);
    setProperty("TxStallRecoveries", fStallRecoveries, 64);
}

bool
HarborEthernet::configureInterface(IONetworkInterface *interface)
{
    if (!IOEthernetController::configureInterface(interface)) {
        return false;
    }
    IONetworkData *data = interface->getParameter(kIONetworkStatsKey);
    fNetStats = data != NULL ? (IONetworkStats *)data->getBuffer() : NULL;
    data = interface->getParameter(kIOEthernetStatsKey);
    fEthStats = data != NULL ? (IOEthernetStats *)data->getBuffer() : NULL;
    return true;
}

IOReturn
HarborEthernet::enable(IONetworkInterface *interface)
{
    (void)interface;

    if (fEnabled) {
        return kIOReturnSuccess;
    }
    if (fRegs == NULL) {
        return kIOReturnNotReady;
    }
    if (stopMac() != kIOReturnSuccess) {
        IOLog("HarborEthernet: the DMA does not stop, STATUS 0x%08x\n", readReg(HARBOR_ETH_STATUS));
        return kIOReturnTimeout;
    }
    startRings();
    fEnabled = true;
    fLinkUp = false;
    pollLink();
    fLinkMs = 0;
    fTimer->setTimeoutMS(fUseInterrupt ? IRQ_POLL_MS : POLL_MS);
    return kIOReturnSuccess;
}

IOReturn
HarborEthernet::disable(IONetworkInterface *interface)
{
    (void)interface;

    if (!fEnabled) {
        return kIOReturnSuccess;
    }
    fTimer->cancelTimeout();
    IOSimpleLockLock(fTxLock);
    fEnabled = false;
    fTxOpen = false;
    IOSimpleLockUnlock(fTxLock);
    writeReg(HARBOR_ETH_INT_ENABLE, 0);
    IOReturn ret = stopMac();
    if (ret != kIOReturnSuccess) {
        IOLog("HarborEthernet: the DMA does not stop, STATUS 0x%08x\n", readReg(HARBOR_ETH_STATUS));
    }
    readHwCounters();
    publishCounters();
    fLinkUp = false;
    setLinkStatus(kIONetworkLinkValid, NULL);
    return ret;
}

IOReturn
HarborEthernet::getHardwareAddress(IOEthernetAddress *addr)
{
    if (addr == NULL) {
        return kIOReturnBadArgument;
    }
    *addr = fMac;
    return kIOReturnSuccess;
}

IOReturn
HarborEthernet::setHardwareAddress(const IOEthernetAddress *addr)
{
    if (addr == NULL || fRegs == NULL) {
        return kIOReturnBadArgument;
    }
    fMac = *addr;
    if (fRunning) {
        writeReg(HARBOR_ETH_CTRL, fCtrl | HARBOR_ETH_CTRL_TX_EN);
        bool stopped = false;
        for (UInt32 elapsed = 0; !(stopped = rxStopped(readReg(HARBOR_ETH_STATUS)));) {
            if (!pollStep(&elapsed, STOP_US)) {
                break;
            }
        }
        if (!stopped) {
            IOLog("HarborEthernet: RX does not stop for the address change, STATUS 0x%08x\n",
                readReg(HARBOR_ETH_STATUS));
        }
    }
    writeMacAddress();
    writeCtrl();
    return kIOReturnSuccess;
}

// Multicast needs the hash or promisc. All multicast is an MC_HASH of all
// ones, or promisc with no hash.
IOReturn
HarborEthernet::getPacketFilters(UInt32 *filters) const
{
    bool promisc = (fCaps & HARBOR_ETH_CAPS_PROMISC) != 0;
    bool multicast = promisc || (fCaps & HARBOR_ETH_CAPS_MC_HASH) != 0;
    *filters = kIOPacketFilterUnicast | kIOPacketFilterBroadcast
        | (multicast ? kIOPacketFilterMulticast | kIOPacketFilterMulticastAll : 0)
        | (promisc ? kIOPacketFilterPromiscuous : 0);
    return kIOReturnSuccess;
}

IOReturn
HarborEthernet::enablePacketFilter(
    const OSSymbol *group, UInt32 aFilter, UInt32 enabledFilters, IOOptionBits options)
{
    if (group == gIONetworkFilterGroup && aFilter == kIOPacketFilterMulticastAll) {
        fMulticastAll = true;
        writeFilter();
        return kIOReturnSuccess;
    }
    return IOEthernetController::enablePacketFilter(group, aFilter, enabledFilters, options);
}

IOReturn
HarborEthernet::disablePacketFilter(
    const OSSymbol *group, UInt32 aFilter, UInt32 enabledFilters, IOOptionBits options)
{
    if (group == gIONetworkFilterGroup && aFilter == kIOPacketFilterMulticastAll) {
        fMulticastAll = false;
        writeFilter();
        return kIOReturnSuccess;
    }
    return IOEthernetController::disablePacketFilter(group, aFilter, enabledFilters, options);
}

IOReturn
HarborEthernet::setPromiscuousMode(bool active)
{
    if (active && (fCaps & HARBOR_ETH_CAPS_PROMISC) == 0) {
        return kIOReturnUnsupported;
    }
    fPromisc = active;
    writeFilter();
    return kIOReturnSuccess;
}

IOReturn
HarborEthernet::setMulticastMode(bool active)
{
    fMulticast = active;
    writeFilter();
    return kIOReturnSuccess;
}

IOReturn
HarborEthernet::setMulticastList(IOEthernetAddress *addrs, UInt32 count)
{
    fHashLo = 0;
    fHashHi = 0;
    for (UInt32 i = 0; i < count; i++) {
        UInt32 index = hashIndex(addrs[i].bytes);
        if (index < 32) {
            fHashLo |= 1U << index;
        } else {
            fHashHi |= 1U << (index - 32);
        }
    }
    writeFilter();
    return kIOReturnSuccess;
}

const OSString *
HarborEthernet::newVendorString(void) const
{
    return OSString::withCString("Lilith Semiconductor");
}

const OSString *
HarborEthernet::newModelString(void) const
{
    return OSString::withCString("Harbor Ethernet MAC");
}
