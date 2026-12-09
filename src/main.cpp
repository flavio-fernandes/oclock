#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <stdexcept>
#include <string>
#include <thread>         // std::thread

#include "buildVersion.h"
#include "gpio/Gpio.h"
#include "spi/SpiOutput.h"
#include "adc/AnalogInput.h"
#include "threadsMain.h"
#include "timerTick.h"
#include "lightSensor.h"
#include "motionSensor.h"
#include "mqttClient.h"
#include "dictionary.h"
#include "inbox.h"
#include "webHandlerInternal.h"
#include "display.h"
#include "ledStrip.h"

extern void displayMain(const ThreadParam& threadParam);
extern void timerTickMain(const ThreadParam& threadParam);
extern void lightSensorMain(const ThreadParam& threadParam);
extern void motionSensorMain(const ThreadParam& threadParam);
extern void mqttClientMain(const ThreadParam& threadParam);
extern void dictionaryMain(const ThreadParam& threadParam);
extern void ledStripMain(const ThreadParam& threadParam);

extern void pulsar_parse_args(int argc, char *argv[]);
extern int pulsar_main();

typedef void (*ThreadMainFunction)(const ThreadParam& threadParam);
typedef struct {
  std::thread* threadP;
  ThreadMainFunction threadMainFunction;
} ThreadInfo;

void allocThreadInfoArray(ThreadInfo*& threadInfo) {
  threadInfo = (ThreadInfo*) malloc(threadIdCount * sizeof(*threadInfo));
  for (int i=0; i < threadIdCount; ++i) {
    threadInfo[i].threadP = 0;
    switch ( (ThreadId) i ) {
      case threadIdDisplay:
	threadInfo[i].threadMainFunction = displayMain;
	break;
      case threadIdLedStrip:
	threadInfo[i].threadMainFunction = ledStripMain;
        break;
    case threadIdTimerTick:
      threadInfo[i].threadMainFunction = timerTickMain;
      break;
    case threadIdLightSensor:
      threadInfo[i].threadMainFunction = lightSensorMain;
      break;
    case threadIdMotionSensor:
      threadInfo[i].threadMainFunction = motionSensorMain;
      break;
    case threadIdMqttClient:
      threadInfo[i].threadMainFunction = mqttClientMain;
      break;
    case threadIdDictionary:
      threadInfo[i].threadMainFunction = dictionaryMain;
      break;
    default:
	throw std::runtime_error( "allocThreadInfoArray got bad ThreadId: " + std::to_string(i) );
        break;
    }
  }
}

void deAllocThreadInfoArray(ThreadInfo*& threadInfo) {
  free(threadInfo);
  threadInfo = 0;
}

void sendTerminateMessage(InboxRegistry& inboxRegistry, ThreadId threadId) {
  const InboxMsg msg(inboxMsgTypeTerminate);
  inboxRegistry.getInbox(threadId).addMessage(msg);
}

int main (int argc, char* argv[])
{
  // A version query needs neither device access nor application threads.
  if (argc == 2 && strcmp(argv[1], "--version") == 0) {
    printf("oclock %s\n", OCLOCK_BUILD_VERSION);
    return EXIT_SUCCESS;
  }

  InboxRegistry& inboxRegistry = InboxRegistry::bind();
  std::recursive_mutex gpioLockMutex;
  std::unique_ptr<Gpio> gpio = createGpio();
  std::unique_ptr<SpiOutput> stripSpiOutput = createStripSpiOutput();
  std::unique_ptr<AnalogInput> analogInput = createAnalogInput();
  ThreadInfo* threadInfo = 0;
  ThreadParam threadParam = {argc, argv, &gpioLockMutex, gpio.get(),
                             stripSpiOutput.get(), analogInput.get()};

  if (!gpio->initialize()) {
    fprintf(stderr, "Unable to initialize GPIO access\n");
    return EXIT_FAILURE;
  }
  if (stripSpiOutput && !stripSpiOutput->initialize()) {
    fprintf(stderr, "Unable to initialize strip SPI output\n");
    return EXIT_FAILURE;
  }
  if (!analogInput || !analogInput->initialize()) {
    fprintf(stderr, "Unable to initialize analog input\n");
    return EXIT_FAILURE;
  }
  WebHandlerInternal::bind().start();

  // parse args in pulsar before unleashing the other threads, because
  // it uses a non-thread safe parser
  pulsar_parse_args(argc, argv);

  // A startup failure (for example, an invalid bind address) can reach the
  // termination broadcast immediately after the threads are launched. Create
  // every inbox first so a thread that has not started running yet cannot miss
  // that message and make shutdown hang on join.
  for (int i=0; i < threadIdCount; ++i) {
    inboxRegistry.getInbox(static_cast<ThreadId>(i));
  }
  
  allocThreadInfoArray(threadInfo);
  for (int i=0; i < threadIdCount; ++i) {
    threadInfo[i].threadP = new std::thread(threadInfo[i].threadMainFunction, threadParam);
  }

  const int pulsarResult = pulsar_main();
  
  /* if we made it here, pulsar server is done and its time to stop
   * all remaining threads.
   */

  /* Synchronize the completion of each thread. But make threadIdTimerTick stop last */
  inboxRegistry.broadcast(inboxMsgTypeTerminate, threadIdTimerTick);
  for (int i=0; i < threadIdCount; ++i) {
    if (i == threadIdTimerTick) continue;
    threadInfo[i].threadP->join();
    delete threadInfo[i].threadP;
  }
  sendTerminateMessage(inboxRegistry, threadIdTimerTick);
  threadInfo[threadIdTimerTick].threadP->join();
  delete threadInfo[threadIdTimerTick].threadP;

  LightSensor::shutdown();
  MotionSensor::shutdown();
  WebHandlerInternal::shutdown();
  Display::shutdown();
  LedStrip::shutdown();
  MqttClient::shutdown();
  Dictionary::shutdown();
  TimerTick::shutdown();
  InboxRegistry::shutdown();

  deAllocThreadInfoArray(threadInfo);

  return pulsarResult;
}
