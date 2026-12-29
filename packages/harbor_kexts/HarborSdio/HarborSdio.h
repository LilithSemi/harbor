// Copyright (c) 2026 Lilith Semiconductor, SPDX-License-Identifier: BSD-2-Clause
#ifndef _HARBOR_SDIO_H
#define _HARBOR_SDIO_H

#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IODMACommand.h>
#include <IOKit/IOFilterInterruptEventSource.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/storage/IOBlockStorageDevice.h>
#include <libkern/c++/OSSharedPtr.h>

// HarborSdioController registers. Each one is 32 bits in its own 8 byte slot.
#define HARBOR_SDIO_CTRL          0x00
#define HARBOR_SDIO_STATUS        0x08
#define HARBOR_SDIO_CLK_DIV       0x10
#define HARBOR_SDIO_CMD           0x18
#define HARBOR_SDIO_CMD_ARG       0x20
#define HARBOR_SDIO_RESP0         0x28
#define HARBOR_SDIO_DATA          0x48
#define HARBOR_SDIO_BLK_SIZE      0x50
#define HARBOR_SDIO_BLK_COUNT     0x58
#define HARBOR_SDIO_INT_STATUS    0x60
#define HARBOR_SDIO_INT_ENABLE    0x68
#define HARBOR_SDIO_ADMA_ADDR     0x70
#define HARBOR_SDIO_DATA_TIMEOUT  0x78
#define HARBOR_SDIO_ADMA_ERR      0x80
#define HARBOR_SDIO_ADMA_ERR_ADDR 0x88
#define HARBOR_SDIO_DIAG          0x90
#define HARBOR_SDIO_REG_SIZE      0x98

#define HARBOR_SDIO_CTRL_ENABLE      0x001
#define HARBOR_SDIO_CTRL_WIDTH4      0x010
#define HARBOR_SDIO_CTRL_SAMPLE_FALL 0x100
#define HARBOR_SDIO_CTRL_DAT_RESET   0x200

#define HARBOR_SDIO_STATUS_CARD       0x001
#define HARBOR_SDIO_STATUS_BUSY       0x100
#define HARBOR_SDIO_STATUS_DATA_READY 0x200

#define HARBOR_SDIO_CMD_RESP_NONE  (0 << 6)
#define HARBOR_SDIO_CMD_RESP_SHORT (1 << 6)
#define HARBOR_SDIO_CMD_RESP_LONG  (2 << 6)
#define HARBOR_SDIO_CMD_RESP_BUSY  (3 << 6)
#define HARBOR_SDIO_CMD_RESP_MASK  (3 << 6)
#define HARBOR_SDIO_CMD_DATA       (1 << 8)
#define HARBOR_SDIO_CMD_READ       (1 << 9)
#define HARBOR_SDIO_CMD_DMA        (1 << 10)
#define HARBOR_SDIO_CMD_TABLE      (1 << 11)
#define HARBOR_SDIO_CMD_NO_CRC     (1 << 12)
#define HARBOR_SDIO_CMD_NO_INDEX   (1 << 13)

#define HARBOR_SDIO_INT_CMD_DONE     0x001
#define HARBOR_SDIO_INT_DATA_DONE    0x002
#define HARBOR_SDIO_INT_DATA_CRC     0x008
#define HARBOR_SDIO_INT_CMD_TIMEOUT  0x010
#define HARBOR_SDIO_INT_WRITE_ERR    0x020
#define HARBOR_SDIO_INT_RX_OVERRUN   0x040
#define HARBOR_SDIO_INT_ADMA_ERR     0x080
#define HARBOR_SDIO_INT_DATA_TIMEOUT 0x100
#define HARBOR_SDIO_INT_CMD_CRC      0x200
#define HARBOR_SDIO_INT_CMD_END      0x400
#define HARBOR_SDIO_INT_CMD_INDEX    0x800
#define HARBOR_SDIO_INT_ALL          0xFFF
#define HARBOR_SDIO_INT_CMD_ERRS                                                                             \
    (HARBOR_SDIO_INT_CMD_TIMEOUT | HARBOR_SDIO_INT_CMD_CRC | HARBOR_SDIO_INT_CMD_END                         \
        | HARBOR_SDIO_INT_CMD_INDEX)
#define HARBOR_SDIO_INT_DATA_ERRS                                                                            \
    (HARBOR_SDIO_INT_DATA_CRC | HARBOR_SDIO_INT_WRITE_ERR | HARBOR_SDIO_INT_RX_OVERRUN                       \
        | HARBOR_SDIO_INT_ADMA_ERR | HARBOR_SDIO_INT_DATA_TIMEOUT)

// ADMA descriptor: word 0 is the buffer address, word 1 has the byte length
// in [15:0] and the end flag in [31].
#define HARBOR_SDIO_DESC_END 0x80000000

struct HarborSdioCommand;

// Block storage on the SD card of a Harbor SD host controller.
class HarborSdio : public IOBlockStorageDevice
{
    OSDeclareDefaultStructors(HarborSdio)

private:
    IOService *fProvider;
    OSSharedPtr<IOMemoryMap> fMap;
    volatile UInt8 *fRegs;

    // fRequestLock holds one request on the controller at a time. The waiter
    // sleeps on fEventLock and the interrupt action wakes it.
    IOLock *fRequestLock;
    IOLock *fEventLock;
    OSSharedPtr<IOWorkLoop> fWorkLoop;
    OSSharedPtr<IOFilterInterruptEventSource> fInterrupt;
    bool fInterruptAdded;
    bool fUseInterrupt;
    bool fInterruptPending;
    volatile bool fFilterSeen;
    volatile SInt32 fFiltersRunning;

    OSSharedPtr<IODMACommand> fDma;
    OSSharedPtr<IOBufferMemoryDescriptor> fTable;
    bool fTablePrepared;
    volatile UInt32 *fTableWords;
    UInt32 fTableAddress;

    UInt32 fInputHz;
    UInt32 fMaxHz;
    UInt32 fBusWidth;
    UInt32 fBusyClocks;
    UInt32 fSdHz;
    UInt32 fCtrl;

    bool fStopping;
    bool fCardReady;
    bool fHighSpeed;
    bool fWriteProtected;
    UInt32 fRca;
    UInt32 fCid[4];
    UInt32 fCsd[4];
    UInt64 fBlocks;
    char fVendor[16];
    char fProduct[8];
    char fRevision[8];
    char fInfo[48];

    UInt64 fRetries;
    UInt64 fCmdCrcErrors;
    UInt64 fCmdTimeouts;
    UInt64 fDataCrcErrors;
    UInt64 fDataTimeouts;
    UInt64 fAdmaErrors;
    UInt64 fWriteErrors;
    UInt64 fDatResets;
    UInt64 fInterrupts;
    UInt64 fInterruptsMissed;
    UInt32 fMissedInARow;
    UInt64 fPublishedSum;

    UInt32 readReg(UInt32 offset);
    void writeReg(UInt32 offset, UInt32 value);
    bool startFailed(IOService *provider);
    bool setupInterrupt(void);
    void teardown(void);
    bool interruptFilter(IOFilterInterruptEventSource *sender);
    bool claimInterrupt(volatile UInt8 *regs);
    void interruptOccurred(IOInterruptEventSource *sender, int count);
    void sleepForInterrupt(UInt32 enable);
    void publishCounters(void);

    UInt32 usForClocks(UInt64 clocks);
    UInt32 busyWaitUs(void);
    void setClock(UInt32 hz);
    IOReturn waitIdle(UInt32 timeoutUs, UInt32 *ints);
    IOReturn datReset(void);
    IOReturn execute(HarborSdioCommand *c);
    IOReturn classify(HarborSdioCommand *c, bool *retry);
    IOReturn run(HarborSdioCommand *c);
    IOReturn command(UInt32 index, UInt32 arg, UInt32 flags, UInt32 *resp);
    IOReturn appCommand(UInt32 index, UInt32 arg, UInt32 flags, UInt32 *resp);
    void stopTransmission(void);
    IOReturn switchHighSpeed(void);
    IOReturn waitTransfer(void);
    IOReturn endMultiBlock(void);
    IOReturn initCard(void);
    void describeCard(void);
    IOReturn transferChunk(bool write, UInt64 block, UInt32 nblks, UInt64 offset);
    IOReturn readWrite(bool write, UInt64 block, UInt64 nblks, IOMemoryDescriptor *buffer, UInt64 *done);

public:
    virtual bool init(OSDictionary *properties = NULL) APPLE_KEXT_OVERRIDE;
    virtual void free(void) APPLE_KEXT_OVERRIDE;
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void stop(IOService *provider) APPLE_KEXT_OVERRIDE;

    virtual IOReturn doAsyncReadWrite(IOMemoryDescriptor *buffer, UInt64 block, UInt64 nblks,
        IOStorageAttributes *attributes, IOStorageCompletion *completion) APPLE_KEXT_OVERRIDE;
    virtual IOReturn doSynchronize(
        UInt64 block, UInt64 nblks, IOStorageSynchronizeOptions options = 0) APPLE_KEXT_OVERRIDE;
    virtual IOReturn doEjectMedia(void) APPLE_KEXT_OVERRIDE;
    virtual IOReturn doFormatMedia(UInt64 byteCapacity) APPLE_KEXT_OVERRIDE;
    virtual UInt32 doGetFormatCapacities(
        UInt64 *capacities, UInt32 capacitiesMaxCount) const APPLE_KEXT_OVERRIDE;
    virtual char *getVendorString(void) APPLE_KEXT_OVERRIDE;
    virtual char *getProductString(void) APPLE_KEXT_OVERRIDE;
    virtual char *getRevisionString(void) APPLE_KEXT_OVERRIDE;
    virtual char *getAdditionalDeviceInfoString(void) APPLE_KEXT_OVERRIDE;
    virtual IOReturn reportBlockSize(UInt64 *blockSize) APPLE_KEXT_OVERRIDE;
    virtual IOReturn reportEjectability(bool *isEjectable) APPLE_KEXT_OVERRIDE;
    virtual IOReturn reportMaxValidBlock(UInt64 *maxBlock) APPLE_KEXT_OVERRIDE;
    virtual IOReturn reportMediaState(bool *mediaPresent, bool *changedState = 0) APPLE_KEXT_OVERRIDE;
    virtual IOReturn reportRemovability(bool *isRemovable) APPLE_KEXT_OVERRIDE;
    virtual IOReturn reportWriteProtection(bool *isWriteProtected) APPLE_KEXT_OVERRIDE;
    virtual IOReturn getWriteCacheState(bool *enabled) APPLE_KEXT_OVERRIDE;
};

#endif
