// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_ETHERNET_H
#define _HARBOR_ETHERNET_H

#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IOFilterInterruptEventSource.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/network/IOEthernetController.h>
#include <IOKit/network/IOEthernetInterface.h>
#include <IOKit/network/IOEthernetStats.h>
#include <IOKit/network/IONetworkStats.h>
#include <libkern/c++/OSSharedPtr.h>

// HarborEthernet registers, 32 bits each.
#define HARBOR_ETH_ID           0x000
#define HARBOR_ETH_HW_CAPS      0x004
#define HARBOR_ETH_CTRL         0x008
#define HARBOR_ETH_STATUS       0x00C
#define HARBOR_ETH_INT_STATUS   0x010
#define HARBOR_ETH_INT_ENABLE   0x014
#define HARBOR_ETH_MAC_LO       0x018
#define HARBOR_ETH_MAC_HI       0x01C
#define HARBOR_ETH_MC_HASH_LO   0x020
#define HARBOR_ETH_MC_HASH_HI   0x024
#define HARBOR_ETH_TX_RING_LO   0x030
#define HARBOR_ETH_TX_RING_HI   0x034
#define HARBOR_ETH_TX_RING_SIZE 0x038
#define HARBOR_ETH_TX_TAIL      0x03C
#define HARBOR_ETH_TX_HEAD      0x040
#define HARBOR_ETH_RX_RING_LO   0x050
#define HARBOR_ETH_RX_RING_HI   0x054
#define HARBOR_ETH_RX_RING_SIZE 0x058
#define HARBOR_ETH_RX_TAIL      0x05C
#define HARBOR_ETH_RX_HEAD      0x060
#define HARBOR_ETH_MDIO_CTRL    0x070
#define HARBOR_ETH_MDIO_DATA    0x074
#define HARBOR_ETH_MDIO_DIV     0x078
#define HARBOR_ETH_TX_FRAMES    0x080
#define HARBOR_ETH_RX_FRAMES    0x084
#define HARBOR_ETH_RX_FCS_ERR   0x088
#define HARBOR_ETH_RX_MISSED    0x08C
#define HARBOR_ETH_RX_OVERFLOW  0x090
#define HARBOR_ETH_RX_RUNT      0x094
#define HARBOR_ETH_RX_OVERSIZE  0x098
#define HARBOR_ETH_REG_SIZE     0x0A4

#define HARBOR_ETH_ID_VALUE 0x45544831

#define HARBOR_ETH_CAPS_GIGABIT 0x008
#define HARBOR_ETH_CAPS_MC_HASH 0x010
#define HARBOR_ETH_CAPS_PROMISC 0x020
#define HARBOR_ETH_CAPS_GMII    0x400
#define HARBOR_ETH_CAPS_DESC(c) (((c) >> 12) & 0xF)

#define HARBOR_ETH_CTRL_TX_EN       0x001
#define HARBOR_ETH_CTRL_RX_EN       0x002
#define HARBOR_ETH_CTRL_PROMISC     0x004
#define HARBOR_ETH_CTRL_SPEED_SHIFT 4
#define HARBOR_ETH_CTRL_SPEED_MASK  0x030
#define HARBOR_ETH_CTRL_SOFT_RESET  0x080

#define HARBOR_ETH_STATUS_TX_RUNNING  0x0001
#define HARBOR_ETH_STATUS_RX_RUNNING  0x0002
#define HARBOR_ETH_STATUS_TX_RING_ERR 0x0004
#define HARBOR_ETH_STATUS_RX_RING_ERR 0x0008
#define HARBOR_ETH_STATUS_RX_CLK_LOST 0x0010
#define HARBOR_ETH_STATUS_TX_CLK_LOST 0x0020
#define HARBOR_ETH_STATUS_BUS_ERRS    0x00C0
#define HARBOR_ETH_STATUS_TX_SPEED(s) (((s) >> 8) & 3)
#define HARBOR_ETH_STATUS_TX_STALL    0x0400
#define HARBOR_ETH_STATUS_PHY_RESET   0x1000

#define HARBOR_ETH_INT_TX_DONE   0x01
#define HARBOR_ETH_INT_RX_DONE   0x02
#define HARBOR_ETH_INT_TX_ERR    0x04
#define HARBOR_ETH_INT_RX_ERR    0x08
#define HARBOR_ETH_INT_RX_MISSED 0x10
#define HARBOR_ETH_INT_ALL       0x1F

#define HARBOR_ETH_MDIO_PHY_SHIFT 5
#define HARBOR_ETH_MDIO_WRITE     0x0400
#define HARBOR_ETH_MDIO_START     0x1000
#define HARBOR_ETH_MDIO_BUSY      0x2000

// CTRL speed codes.
#define HARBOR_ETH_SPEED_10   0
#define HARBOR_ETH_SPEED_100  1
#define HARBOR_ETH_SPEED_1000 2

// Descriptor of 16 bytes: word 0 and 1 the buffer address, word 2 the
// length in [15:0] and the flags, word 3 the status the MAC writes back.
#define HARBOR_ETH_DESC_SOP 0x00010000
#define HARBOR_ETH_DESC_EOP 0x00020000
#define HARBOR_ETH_DESC_IRQ 0x00040000
#define HARBOR_ETH_DESC_OWN 0x80000000

#define HARBOR_ETH_TX_DONE       0x1
#define HARBOR_ETH_TX_CODE(w3)   (((w3) >> 1) & 7)
#define HARBOR_ETH_RX_LENGTH(w3) ((w3) & 0xFFFF)
#define HARBOR_ETH_RX_CODE(w3)   (((w3) >> 22) & 7)

#define HARBOR_ETH_TX_LOG   6
#define HARBOR_ETH_RX_LOG   7
#define HARBOR_ETH_TX_N     (1 << HARBOR_ETH_TX_LOG)
#define HARBOR_ETH_RX_N     (1 << HARBOR_ETH_RX_LOG)
#define HARBOR_ETH_BUF      2048
#define HARBOR_ETH_PAGE     4096
#define HARBOR_ETH_PER_PAGE (HARBOR_ETH_PAGE / HARBOR_ETH_BUF)

// One page of DMA memory below 4 GB, physically contiguous.
struct HarborEthPage {
    IOBufferMemoryDescriptor *md;
    UInt8 *virt;
    UInt32 phys;
};

// Ethernet controller for the Harbor Ethernet MAC with descriptor DMA.
class HarborEthernet : public IOEthernetController
{
    OSDeclareDefaultStructors(HarborEthernet)

private:
    IOService *fProvider;
    OSSharedPtr<IOMemoryMap> fMap;
    volatile UInt8 *fRegs;
    UInt32 fCaps;
    UInt32 fInputHz;
    UInt32 fMaxMbps;

    IOWorkLoop *fWorkLoop;
    OSSharedPtr<IOTimerEventSource> fTimer;
    OSSharedPtr<IOFilterInterruptEventSource> fInterrupt;
    bool fTimerAdded;
    bool fInterruptAdded;
    bool fUseInterrupt;
    IOEthernetInterface *fNetif;
    IONetworkStats *fNetStats;
    IOEthernetStats *fEthStats;

    // fTxLock holds the TX ring between outputPacket() and the work loop.
    IOSimpleLock *fTxLock;
    HarborEthPage fDescPage;
    HarborEthPage fTxPages[HARBOR_ETH_TX_N / HARBOR_ETH_PER_PAGE];
    HarborEthPage fRxPages[HARBOR_ETH_RX_N / HARBOR_ETH_PER_PAGE];
    volatile UInt32 *fTxDesc;
    volatile UInt32 *fRxDesc;
    UInt32 fTxGiven;
    UInt32 fTxDone;
    UInt32 fRxGiven;
    UInt32 fRxDone;
    UInt32 fTxLastDone;
    UInt32 fTxStuckMs;

    IOEthernetAddress fMac;
    // fCtrl has the CTRL bits other than tx_en and rx_en, fRunning sets both.
    UInt32 fCtrl;
    bool fRunning;
    bool fTxOpen;
    bool fEnabled;
    bool fPromisc;
    bool fMulticast;
    bool fMulticastAll;
    UInt32 fHashLo;
    UInt32 fHashHi;

    UInt32 fPhy;
    UInt32 fPhyId;
    bool fPhyHas1000;
    bool fPhyGigabit;
    UInt32 fAdvertise;
    bool fLinkUp;
    UInt32 fLinkCode;
    UInt32 fLinkMs;
    bool fNoCommonLogged;
    bool fSpeedFailLogged;
    bool fStopFailLogged;
    bool fRingLogged;
    UInt32 fRestartsInTick;

    UInt32 fHwBase[5];
    UInt64 fHwCount[5];
    UInt64 fTxErrors;
    UInt64 fRxErrors;
    UInt64 fRxNoBuffers;
    UInt64 fRingRestarts;
    UInt64 fRingErrors;
    UInt64 fTxTimeouts;
    UInt64 fInterrupts;
    UInt64 fStallRecoveries;
    UInt64 fPublishedSum;

    UInt32 readReg(UInt32 offset);
    void writeReg(UInt32 offset, UInt32 value);
    bool startFailed(IOService *provider);
    void teardown(void);
    bool allocPage(HarborEthPage *page);
    void freePage(HarborEthPage *page);
    bool allocRings(void);
    void freeRings(void);
    void readMacAddress(void);
    void writeMacAddress(void);
    void writeCtrl(void);
    void writeFilter(void);
    bool setupInterrupt(void);
    bool interruptFilter(IOFilterInterruptEventSource *sender);
    void interruptOccurred(IOInterruptEventSource *sender, int count);
    static void timerFired(OSObject *owner, IOTimerEventSource *sender);
    void slowTick(void);

    IOReturn pollReg(UInt32 offset, UInt32 mask, UInt32 value, UInt32 timeoutUs);
    IOReturn mdioRead(UInt32 reg, UInt32 *value);
    IOReturn mdioWrite(UInt32 reg, UInt32 value);
    bool findPhy(void);
    IOReturn initPhy(void);
    IOReturn restartAutoneg(void);
    bool publishMedia(void);
    void pollLink(void);
    IOReturn setSpeed(UInt32 code);
    bool txStopped(UInt32 status);
    bool rxStopped(UInt32 status);

    IOReturn stopMac(void);
    void startRings(void);
    void restartRings(const char *why);
    void reclaimTxLocked(void);
    void dropRx(bool resource);
    void serviceRx(void);
    void service(void);
    void readHwCounters(void);
    void publishCounters(void);

public:
    virtual bool init(OSDictionary *properties = NULL) APPLE_KEXT_OVERRIDE;
    virtual void free(void) APPLE_KEXT_OVERRIDE;
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void stop(IOService *provider) APPLE_KEXT_OVERRIDE;

    virtual bool createWorkLoop(void) APPLE_KEXT_OVERRIDE;
    virtual IOWorkLoop *getWorkLoop(void) const APPLE_KEXT_OVERRIDE;
    virtual IOOutputQueue *createOutputQueue(void) APPLE_KEXT_OVERRIDE;
    virtual bool configureInterface(IONetworkInterface *interface) APPLE_KEXT_OVERRIDE;

    virtual IOReturn enable(IONetworkInterface *interface) APPLE_KEXT_OVERRIDE;
    virtual IOReturn disable(IONetworkInterface *interface) APPLE_KEXT_OVERRIDE;
    virtual UInt32 outputPacket(mbuf_t m, void *param) APPLE_KEXT_OVERRIDE;
    virtual IOReturn selectMedium(const IONetworkMedium *medium) APPLE_KEXT_OVERRIDE;

    virtual IOReturn getHardwareAddress(IOEthernetAddress *addr) APPLE_KEXT_OVERRIDE;
    virtual IOReturn setHardwareAddress(const IOEthernetAddress *addr) APPLE_KEXT_OVERRIDE;
    virtual IOReturn setPromiscuousMode(bool active) APPLE_KEXT_OVERRIDE;
    virtual IOReturn setMulticastMode(bool active) APPLE_KEXT_OVERRIDE;
    virtual IOReturn setMulticastList(IOEthernetAddress *addrs, UInt32 count) APPLE_KEXT_OVERRIDE;
    virtual IOReturn getPacketFilters(UInt32 *filters) const APPLE_KEXT_OVERRIDE;
    virtual IOReturn enablePacketFilter(const OSSymbol *group, UInt32 aFilter, UInt32 enabledFilters,
        IOOptionBits options = 0) APPLE_KEXT_OVERRIDE;
    virtual IOReturn disablePacketFilter(const OSSymbol *group, UInt32 aFilter, UInt32 enabledFilters,
        IOOptionBits options = 0) APPLE_KEXT_OVERRIDE;

    virtual const OSString *newVendorString(void) const APPLE_KEXT_OVERRIDE;
    virtual const OSString *newModelString(void) const APPLE_KEXT_OVERRIDE;
};

#endif
