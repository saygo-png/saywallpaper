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

data LayerEvent
  = Configure Word32
  | Closed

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
      onEventDo x = modifyIORef env.eventHandlers $ (:) $ EventHandler (const x)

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
  registry <- newObject wlDisplay Request_wl_display_get_registry

  putStrLn "Binding to required interfaces..."

  roundtrip

  wl_shm <- bindToInterface registry
  wl_compositor <- bindToInterface registry
  zwlr_layer_shell_v1 <- bindToInterface registry

  wl_buffer <- loadWallpaper wl_shm wallpaperPath

  let waitForAnOutput :: Wayland Client ()
      waitForAnOutput = atomically $ readTVar outputs >>= \o -> when (Set.null o) retry

      createWallpaper :: Wayland Client (Wl_surface, Zwlr_layer_surface_v1)
      createWallpaper = do
        surface <- newObject wl_compositor Request_wl_compositor_create_surface
        layerSurface <- newObject zwlr_layer_shell_v1 $ \i ->
          Request_zwlr_layer_shell_v1_get_layer_surface i surface.wlid Nothing Enum_zwlr_layer_shell_v1_layer_background "wallpaper"
        sendMsg layerSurface $ Request_zwlr_layer_surface_v1_set_size (fromIntegral bufferWidth) (fromIntegral bufferHeight)
        sendMsg layerSurface $ Request_zwlr_layer_surface_v1_set_exclusive_zone (-1)

        -- No buffer may be attached before the first configure. This empty commit asks for it.
        sendMsg surface Request_wl_surface_commit

        pure (surface, layerSurface)

      -- Answer every configure by showing the wallpaper, until the compositor closes the surface.
      showUntilClosed :: Wl_surface -> Zwlr_layer_surface_v1 -> Wayland Client ()
      showUntilClosed surface layerSurface =
        atomically (readTQueue layerEvents) >>= \case
          Configure serial -> do
            sendMsg layerSurface $ Request_zwlr_layer_surface_v1_ack_configure serial
            sendMsg surface $ Request_wl_surface_attach (Just wl_buffer.wlid) 0 0
            sendMsg surface Request_wl_surface_commit
            showUntilClosed surface layerSurface
          Closed -> pass

      destroyWallpaper :: Wl_surface -> Zwlr_layer_surface_v1 -> Wayland Client ()
      destroyWallpaper surface layerSurface = do
        sendMsg layerSurface Request_zwlr_layer_surface_v1_destroy
        sendMsg surface Request_wl_surface_destroy

  forever $ do
    waitForAnOutput
    (surface, layerSurface) <- createWallpaper
    showUntilClosed surface layerSurface
    destroyWallpaper surface layerSurface

loadWallpaper :: Wl_shm -> FilePath -> Wayland Client Wl_buffer
loadWallpaper wl_shm wallpaperPath = do
  let frameSize = bufferWidth * bufferHeight * colorChannels

  -- Unlinked right away since the fd keeps the memory alive anyway.
  fd <- liftIO $ shmOpen poolName (ShmOpenFlags True True False True) (unionFileModes ownerReadMode ownerWriteMode)
  liftIO $ shmUnlink poolName
  liftIO . setFdSize fd $ fromIntegral frameSize

  wl_shm_pool <- newObject wl_shm $ \i -> Request_wl_shm_create_pool i fd frameSize
  wl_buffer <- newObject wl_shm_pool $ \i ->
    Request_wl_shm_pool_create_buffer i 0 bufferWidth bufferHeight (bufferWidth * colorChannels) colorFormat

  image <- readFileLBS wallpaperPath
  liftIO $ fdToHandle fd >>= \h -> BSL.hPut h image >> hClose h
  pure wl_buffer
