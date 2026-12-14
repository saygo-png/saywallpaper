{- HLINT ignore "Use camelCase" -}

module Main (main) where

import Config
import Control.Concurrent.STM (TQueue, newTQueueIO, readTQueue, retry, writeTQueue)
import Data.ByteString.Lazy qualified as BSL
import Data.Set qualified as Set
import Relude
import Sayland
import System.IO (hClose)
import System.Posix

table :: ProtocolTable
table = waylandTable <> wlr_layer_shell_unstable_v1Table

data LayerEvent = Configure Word32 | Closed

main :: IO ()
main = do
  wallpaperPath <-
    getArgs >>= \case
      "-i" : p : _ -> pure p
      _ -> putStrLn "Provide a path to the image as an argument using \"-i <path>\"" >> exitFailure
  withWaylandClient table (program wallpaperPath)

program :: FilePath -> Wayland Client ()
program wallpaperPath = do
  ClientEnv env <- ask

  let onEventDo :: (Message e) => (e -> Wayland Client ()) -> Wayland Client ()
      onEventDo x = modifyIORef env.eventHandlers $ (:) $ HandleAfter (const x)

  outputs :: TVar (Set GlobalName) <- newTVarIO mempty
  onEventDo $ \case
    Event_wl_registry_global name iface _ | iface == getInterfaceName (Proxy @Wl_output) -> atomically $ modifyTVar' outputs (Set.insert name)
    Event_wl_registry_global_remove name -> atomically $ modifyTVar' outputs (Set.delete name)
    _ -> pass

  layerEvents :: TQueue LayerEvent <- liftIO newTQueueIO
  onEventDo $ \case
    Event_zwlr_layer_surface_v1_configure serial _ _ -> atomically $ writeTQueue layerEvents (Configure serial)
    Event_zwlr_layer_surface_v1_closed -> atomically $ writeTQueue layerEvents Closed

  wlDisplay <- getWlDisplay
  registry <- newObject wlDisplay #get_registry

  putStrLn "Binding to required interfaces..."

  roundtrip

  wlShm <- bindToInterface Wl_shm registry
  wlCompositor <- bindToInterface Wl_compositor registry
  layerShell <- bindToInterface Zwlr_layer_shell_v1 registry

  wlBuffer <- loadWallpaper wlShm wallpaperPath

  let waitForAnOutput :: Wayland Client ()
      waitForAnOutput = atomically $ readTVar outputs >>= \o -> when (Set.null o) retry

      createWallpaper :: Wayland Client (WlSurface, ZwlrLayerSurfaceV1)
      createWallpaper = do
        surface <- newObject wlCompositor #create_surface
        layerSurface <- newObject layerShell $ #get_layer_surface surface.ref Nothing #background "wallpaper"
        sendMsg layerSurface $ #set_size (fromIntegral bufferWidth) (fromIntegral bufferHeight)
        sendMsg layerSurface $ #set_exclusive_zone (-1)

        -- No buffer may be attached before the first configure. This empty commit asks for it.
        sendMsg surface #commit

        pure (surface, layerSurface)

      -- Answer every configure by showing the wallpaper, until the compositor closes the surface.
      showUntilClosed :: WlSurface -> ZwlrLayerSurfaceV1 -> Wayland Client ()
      showUntilClosed surface layerSurface =
        atomically (readTQueue layerEvents) >>= \case
          Configure serial -> do
            sendMsg layerSurface $ #ack_configure serial
            sendMsg surface $ #attach (Just wlBuffer.ref) 0 0
            sendMsg surface #commit
            showUntilClosed surface layerSurface
          Closed -> pass

      destroyWallpaper :: WlSurface -> ZwlrLayerSurfaceV1 -> Wayland Client ()
      destroyWallpaper surface layerSurface = do
        sendMsg layerSurface #destroy
        sendMsg surface #destroy

  forever $ do
    waitForAnOutput
    (surface, layerSurface) <- createWallpaper
    showUntilClosed surface layerSurface
    destroyWallpaper surface layerSurface

loadWallpaper :: WlShm -> FilePath -> Wayland Client WlBuffer
loadWallpaper wl_shm wallpaperPath = do
  let frameSize = bufferWidth * bufferHeight * colorChannels

  -- Unlinked right away since the fd keeps the memory alive anyway.
  fd <- do
    let shmFlags = ShmOpenFlags True True False True
    liftIO . shmOpen poolName shmFlags $ unionFileModes ownerReadMode ownerWriteMode

  liftIO $ shmUnlink poolName
  liftIO . setFdSize fd $ fromIntegral frameSize

  wlShmPool <- newObject wl_shm $ #create_pool fd frameSize
  wlBuffer <- newObject wlShmPool $ #create_buffer 0 bufferWidth bufferHeight (bufferWidth * colorChannels) colorFormat

  image <- readFileLBS wallpaperPath
  liftIO $ fdToHandle fd >>= \h -> BSL.hPut h image >> hClose h
  pure wlBuffer
